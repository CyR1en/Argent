@testable import ArgentCore
import ArgentRoll
import AppKit
import Foundation
import Testing
@testable import ArgentApp

@MainActor @Suite(.serialized) struct RemoveModelDownloadTests {
    private func waitFor(_ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            guard Date() < deadline else { Issue.record("timed out"); return }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func withoutModel(_ steps: FakeRemovalSteps, onceInstalled: RemovalEngineState? = nil) {
        steps.engine = .absent(LiveRemovalSteps.needsModelWords)
        steps.needsModel = true
        steps.engineOnceInstalled = onceInstalled
    }

    private static let stroke = [CGPoint(x: 0.5, y: 0.5), CGPoint(x: 0.55, y: 0.5)]

    @Test func returnWithNoModelOffersItsDownloadAndTriesNothing() async throws {
        let fixture = try await RemoveFixture()
        defer { fixture.close() }
        let model = fixture.model, frame = fixture.frame, steps = fixture.steps
        model.removeObject(on: frame)
        await model.removalsSettled()
        let made = try #require(fixture.removals.first)
        #expect(!model.remove.needsModel)

        withoutModel(steps)
        model.removeTabShown(for: frame)
        #expect(model.remove.needsModel && model.remove.engine == .absent(LiveRemovalSteps.needsModelWords))
        let before = steps.runs.count
        model.paintRemoval(Self.stroke, on: frame)
        #expect(!model.removeModel.isShown && !model.isShowingModelPack)

        model.commitRemoval(on: frame)
        #expect(model.removeModel.isShown && model.removeModel.presentation == .download && model.removeModel.phase == .idle)
        #expect(model.clipboardNotice == nil && steps.runs.count == before && fixture.rows.count == 1)
        #expect(model.remove.selection.canRemove)
        #expect(model.isSheetShown && model.isShowingModelPack)

        model.removeModel.close()
        model.remakeRemoval(made.id, better: false, on: frame)
        #expect(model.removeModel.isShown && steps.runs.count == before)
        #expect(fixture.rows.first?.caption == nil && fixture.removals == [made])
    }

    @Test func onceTheModelIsInstalledTheEngineIsLookedForAgainAndReturnRemoves() async throws {
        let fixture = try await RemoveFixture()
        defer { fixture.close() }
        let model = fixture.model, frame = fixture.frame, steps = fixture.steps
        withoutModel(steps, onceInstalled: .ready)
        model.removeTabShown(for: frame)
        model.paintRemoval(Self.stroke, on: frame)
        model.commitRemoval(on: frame)
        try #require(model.removeModel.isShown && steps.runs.isEmpty)

        let installed = fixture.folder.appendingPathComponent("Models", isDirectory: true)
        model.removeModel.folder = { installed }
        model.removeModel.installer = { _, folder, step in
            #expect(folder == installed)
            step(.downloading(0.5)); step(.checking); step(.unpacking); step(.done)
        }
        let version = model.removalRuns.modelsVersion
        model.removeModel.start()
        #expect(model.removeModel.isRunning && model.modelPacksFraction != nil)
        try await waitFor { model.removeModel.phase == .done }
        await model.removalsSettled()
        #expect(steps.events.contains(.forgetEngine) && model.removalRuns.modelsVersion == version + 1)
        #expect(!model.remove.needsModel && model.remove.engine == .ready)

        model.removeModel.close()
        #expect(model.remove.selection.canRemove && model.removeModel.phase == .idle)
        model.commitRemoval(on: frame)
        await model.removalsSettled()
        #expect(fixture.removals.count == 1 && steps.runs.count == 1 && !model.removeModel.isShown)
    }

    @Test func warmingBegunBeforeTheEngineWasForgottenStartsNoEngine() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-warm-pass-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = "argent-warm-pass-\(UUID().uuidString)", defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: folder)
            defaults.removePersistentDomain(forName: suite)
        }
        let made = MadeEngines()
        let steps = LiveRemovalSteps(films: try FilmPreviews(stocks: []), library: folder, defaults: defaults, makeEngine: { made.make() })
        let before = steps.warmPass
        await steps.warmModels(compiles: false, pass: before)
        try await waitFor { made.engines.first?.counts.loads == 1 }

        await steps.forgetEngine()
        #expect(made.engines.count == 1 && made.engines[0].state == .idle)
        await steps.warmModels(compiles: true, pass: before)
        try await Task.sleep(for: .milliseconds(100))
        #expect(made.engines.count == 1 && made.engines[0].state == .idle && made.engines[0].counts.loads == 1)

        await steps.warmModels(compiles: false, pass: steps.warmPass)
        try await waitFor { made.engines.count == 2 && made.engines[1].counts.loads == 1 }
        #expect(made.engines[0].counts.loads == 1)

        // Let cool, its idle time runs, and what was decided before that may not stop it.
        let held = steps.warmPass
        steps.cool()
        await made.engines[1].unload()
        await steps.warmModels(compiles: true, pass: held)
        try await Task.sleep(for: .milliseconds(100))
        #expect(made.engines.count == 2 && made.engines[1].state == .idle && made.engines[1].counts.loads == 1)
        await steps.warmModels(compiles: true, pass: steps.warmPass)
        try await waitFor { made.engines[1].counts.loads == 2 }
        await steps.forgetEngine()
    }

    @Test func settingsDeletesTheModelOnlyOnceTheHelperHasGone() async throws {
        let gate = RunGate()
        let fixture = try await RemoveFixture(gate: gate)
        defer { fixture.close() }
        let model = fixture.model, frame = fixture.frame, steps = fixture.steps
        let state = StateBox(.downloaded), log = WordLog()
        model.removeModelInstallStateOverride = { state.value }
        model.removeModelRemover = { folders, support in
            log.add("forgot first: \(steps.events.contains(.forgetEngine)), from \(folders.downloaded.lastPathComponent), helper in \(support.lastPathComponent)")
            if state.fails { throw CocoaError(.fileWriteNoPermission) }
            state.value = .notInstalled
        }
        #expect(model.removeModelInstallState == .downloaded && model.canRemoveRemoveModel)

        model.removeObject(on: frame)
        await gate.arrived(1)
        #expect(!model.canRemoveRemoveModel)
        await model.removeDownloadedRemoveModel()
        #expect(log.words.isEmpty && state.value == .downloaded && !steps.events.contains(.forgetEngine))
        gate.release()
        await model.removalsSettled()
        #expect(model.canRemoveRemoveModel)

        state.fails = true
        let version = model.removalRuns.modelsVersion
        await model.removeDownloadedRemoveModel()
        await model.removalsSettled()
        #expect(log.words == ["forgot first: true, from Models, helper in \(fixture.folder.deletingLastPathComponent().lastPathComponent)"])
        #expect(model.removeModelRemovalError?.hasPrefix("Could not delete Remove’s model") == true)
        #expect(model.removeModelInstallState == .downloaded && !model.isRemovingRemoveModel && model.removalRuns.modelsVersion == version + 1)

        state.fails = false
        await model.removeDownloadedRemoveModel()
        await model.removalsSettled()
        #expect(log.words.count == 2 && model.removeModelRemovalError == nil)
        #expect(model.removeModelInstallState == .notInstalled && !model.canRemoveRemoveModel && !model.isRemovingRemoveModel)
        #expect(model.removeModelInstallState.canDownload)
    }

    @Test func aDownloadUnderWayKeepsSettingsFromDeletingAndStopsForQuit() async throws {
        let fixture = try await RemoveFixture()
        defer { fixture.close() }
        let model = fixture.model, held = HeldInstall(), log = WordLog()
        model.removeModelInstallStateOverride = { .notInstalled(hasDownloadedFiles: true) }
        model.removeModelRemover = { _, _ in log.add("removed") }
        model.removeModel.folder = { fixture.folder.appendingPathComponent("Models", isDirectory: true) }
        model.removeModel.installer = { _, _, _ in try await held.wait() }
        #expect(model.canRemoveRemoveModel)

        model.showRemoveModel()
        model.removeModel.start()
        try await waitFor { held.isWaiting }
        #expect(model.removeModel.isRunning && !model.canRemoveRemoveModel)
        await model.removeDownloadedRemoveModel()
        #expect(log.words.isEmpty)
        model.showWorkspacePage(.settings)
        #expect(!model.removeModel.isShown && model.removeModel.isRunning && model.modelPacksFraction == 0)
        await model.removeModel.cancelForQuit()
        #expect(!model.removeModel.isRunning && model.removeModel.phase == .idle && model.modelPacksFraction == nil)
        #expect(model.canRemoveRemoveModel)
    }

    @Test func oneLicenceScreenAtATimeAndAFailureBehindItIsSeen() async throws {
        let fixture = try await RemoveFixture()
        defer { fixture.close() }
        let model = fixture.model
        model.showMaskModels()
        #expect(model.maskModels.isShown && !model.removeModel.isShown && model.isShowingModelPack)
        model.showRemoveModel()
        #expect(!model.maskModels.isShown && model.removeModel.isShown && model.removeModel.presentation == .download)
        model.showMaskModelsLicences()
        #expect(model.maskModels.isShown && !model.removeModel.isShown)
        model.showRemoveModelLicences()
        #expect(!model.maskModels.isShown && model.removeModel.isShown && model.removeModel.presentation == .licencesOnly && model.removeModel.showsTexts)
        model.removeModel.close()
        #expect(!model.isShowingModelPack && !model.isSheetShown)

        model.removeModel.folder = { fixture.folder.appendingPathComponent("Models", isDirectory: true) }
        model.removeModel.installer = { _, _, _ in throw RemoveModelPack.Failure.download("offline") }
        model.removeModel.start()
        try await waitFor { !model.removeModel.isRunning }
        guard case .failed(let why) = model.removeModel.phase else { Issue.record("expected a failure, got \(model.removeModel.phase)"); return }
        #expect(why.contains("offline") && model.modelPacksWantAttention && model.removeModel.noticeKind == .failed)
        model.showSettings(section: .removeModel)
        #expect(!model.modelPacksWantAttention && model.pendingSettingsSection == .removeModel)
    }

    @Test func theScreenSaysWhoseModelItIsAndWhatItsLicencesAsk() {
        let words = ModelPackWords.removeModel
        #expect(words.title == "Remove’s model" && words.models.map(\.name) == ["ObjectClear", "Stable Diffusion XL", "CLIP ViT-L/14"])
        #expect(words.intro.contains("not part of Argent") && words.intro.contains("by downloading it you accept the terms below"))
        #expect(words.models[0].terms.contains("NTU S-Lab License 1.0") && words.models[0].terms.contains("non-commercial") && words.models[0].terms.contains("© 2025 S-Lab"))
        #expect(words.models[1].terms.contains("CreativeML Open RAIL++-M") && words.models[1].terms.contains("© 2023 Stability AI") && words.models[1].terms.contains("Attachment A"))
        #expect(words.models[2].terms.contains("MIT") && words.models[2].terms.contains("© 2021 OpenAI"))
        #expect(words.condition.contains("non-commercial use only") && words.condition.contains("you agree to the use restrictions"))
        let download = RemoveModelDownload()
        #expect(download.pack == .current && download.pack.parts.count == 3 && download.sizeWords == RemoveModelDownload.formatBytes(RemoveModelPack.current.bytes))
        #expect(LiveRemovalSteps.needsModelWords.contains("Remove’s model is not installed"))
    }

    @Test func settingsReadsWhereTheModelStandsFromTheDisk() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-remove-model-state-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let library = folder.appendingPathComponent("Recipes", isDirectory: true)
        let model = RollModel(bookmarks: BookmarkStore(file: folder.appendingPathComponent("bookmarks.json"), securityScoped: false),
                              stocksDirectory: folder, decisions: AutoDecisionStore(library: library), flagStore: FlagStore(library: library),
                              recipeLibrary: library, previewCache: folder.appendingPathComponent("Linear Previews"), digestsFile: nil,
                              presetStore: PresetStore(folder: folder.appendingPathComponent("Presets", isDirectory: true)))
        let models = folder.appendingPathComponent("Models", isDirectory: true)
        #expect(model.removeModelFolders.downloaded == models && model.removeModel.folder() == models)
        #expect(model.removeModelInstallState == .notInstalled && !model.canRemoveRemoveModel)

        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        for graph in ObjectClearGraph.allCases {
            let file = models.appendingPathComponent(graph.fileName, isDirectory: true)
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
            try Data(repeating: 1, count: 32).write(to: file.appendingPathComponent("main.hash"))
            var manifest = ["recipe id": graph.recipeID, "canary output sha256": graph.canarySHA256, "canary input sha256": graph.canaryInputSHA256]
            if graph == .unet { manifest["weights sha256"] = ObjectClearFolder.weightsSHA256 }
            try JSONSerialization.data(withJSONObject: manifest).write(to: models.appendingPathComponent(graph.manifestName))
        }
        try Data("states".utf8).write(to: models.appendingPathComponent(ObjectClearFolder.textStatesFile))
        #expect(model.removeModelInstallState == .notInstalled)
        model.removalRuns.modelsChanged()
        #expect(model.removeModelInstallState == .downloaded && model.canRemoveRemoveModel)

        await model.removeDownloadedRemoveModel()
        #expect(model.removeModelRemovalError == nil && model.removeModelInstallState == .notInstalled)
        #expect(try FileManager.default.contentsOfDirectory(atPath: models.path).isEmpty)
    }
}

private final class StateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var state: RemoveModelInstallState
    private var failing = false

    init(_ state: RemoveModelInstallState) { self.state = state }

    var value: RemoveModelInstallState {
        get { lock.withLock { state } }
        set { lock.withLock { state = newValue } }
    }
    var fails: Bool {
        get { lock.withLock { failing } }
        set { lock.withLock { failing = newValue } }
    }
}

private final class WordLog: @unchecked Sendable {
    private let lock = NSLock()
    private var said: [String] = []
    func add(_ word: String) { lock.withLock { said.append(word) } }
    var words: [String] { lock.withLock { said } }
}

private final class HeldInstall: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting = false

    var isWaiting: Bool { lock.withLock { waiting } }

    func wait() async throws {
        lock.withLock { waiting = true }
        while true { try await Task.sleep(for: .milliseconds(5)) }
    }
}

private final class MadeEngines: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [FakeRemovalEngine] = []
    var engines: [FakeRemovalEngine] { lock.withLock { all } }
    func make() -> FakeRemovalEngine {
        let engine = FakeRemovalEngine()
        lock.withLock { all.append(engine) }
        return engine
    }
}

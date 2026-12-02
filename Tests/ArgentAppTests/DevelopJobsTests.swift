import ArgentAgent
import ArgentCore
@testable import ArgentRoll
import Foundation
import Testing
@testable import ArgentApp

@MainActor @Suite(.serialized) struct DevelopJobsTests {
    private let connection = UUID()

    private func ask(_ model: RollModel, _ state: AgentState, _ frames: [Frame], ttl: Duration = .seconds(60),
                     checkAccess: @escaping @MainActor () throws(AgentCode) -> Void = {}) throws -> AgentDevelopJob {
        try model.askForDevelop(frames, in: state, connectionID: connection, openingID: model.manualGeneration,
                                requester: "Fixture host", expiresAt: .now.advanced(by: ttl), checkAccess: checkAccess)
    }

    @Test func aQuestionReservesTheSameSlotAsEveryManualStart() async throws {
        try await QuickDevelopStateTests.withModel { model, frames, _ in
            let state = AgentState(), destination = try #require(model.developDestination)
            model.askToDevelop([frames[0]])
            #expect(throws: AgentCode.busy) { try ask(model, state, [frames[0]]) }
            model.cancelQuickDevelop()
            model.showDevelopPage()
            let asked = try ask(model, state, [frames[4], frames[1]])
            let question = try #require(model.agentDevelopQuestion)
            #expect(state.questions.first?.id == asked.id && asked.phase == .asked)
            #expect(question.snapshot.frames == [frames[1], frames[4]])
            #expect(model.workspacePage == .develop && !model.canPerformDevelopPrimary)
            #expect(model.isSheetShown && model.menuState.isSheetShown)
            #expect(model.busyDevelopJobID(connectionID: connection, openingID: model.manualGeneration) == asked.id)
            #expect(model.busyDevelopJobID(connectionID: UUID(), openingID: model.manualGeneration) == nil)
            #expect(throws: AgentCode.busy) { try ask(model, state, [frames[1]]) }
            model.developCommand()
            model.performDevelopPrimary()
            model.develop(resuming: DevelopReport(frames: [frames[1]], outcomes: [.stopped], destination: destination))
            model.startDevelop(to: destination)
            #expect(model.developTask == nil)
            model.showWorkspacePage(.settings)
            #expect(state.questions.first?.id == asked.id && model.workspacePage == .settings)
            model.developCommand()
            #expect(model.workspacePage == .settings)
            question.decline()
            #expect(state.jobs[asked.id]?.phase == .declined && state.questions.isEmpty)
            #expect(model.agentDevelopQuestion == nil && !FileManager.default.fileExists(atPath: destination.path))
            #expect(!model.isSheetShown && !model.menuState.isSheetShown)
            #expect(throws: AgentCode.jobUnknown) {
                try state.developJob(asked.id, connectionID: UUID(), openingID: model.manualGeneration)
            }
            #expect(throws: AgentCode.jobUnknown) {
                try state.developJob(asked.id, connectionID: connection, openingID: UUID())
            }
            let stored = try state.developJob(asked.id, connectionID: connection, openingID: model.manualGeneration)
            #expect(stored.phase == .declined)
        }
    }

    @Test func theConsentQueueAlsoBlocksWorkspaceShortcuts() async throws {
        try await QuickDevelopStateTests.withModel { model, _, _ in
            let service = AgentService()
            service.start(for: model)
            service.state.questions.append(.consent(connection: connection, opening: model.manualGeneration))
            #expect(!model.isLocalSheetShown && model.isSheetShown && model.menuState.isSheetShown)
            service.state.questions.removeAll()
            #expect(!model.isSheetShown && !model.menuState.isSheetShown)
            await service.stop()
        }
    }

    @Test func aLateFolderAndAnswerBelongToTheirOriginalQuestion() async throws {
        try await QuickDevelopStateTests.withModel { model, frames, fixture in
            let state = AgentState(), before = model.developFolder
            let first = try ask(model, state, [frames[0]])
            let original = try #require(model.agentDevelopQuestion)
            original.decline()
            let second = try ask(model, state, [frames[0]])
            let next = try #require(model.agentDevelopQuestion)
            original.chooseFolder(fixture.folder.appendingPathComponent("Late"))
            original.approve()
            #expect(state.jobs[first.id]?.phase == .declined)
            #expect(next.draft.folder == before && state.jobs[second.id]?.phase == .asked)
            #expect(model.developTask == nil)
            next.decline()
        }
    }

    @Test(arguments: [false, true]) func aReturnedOutputRequiresAnotherApproval(sidecar: Bool) async throws {
        try await QuickDevelopStateTests.withModel { model, frames, fixture in
            let frame = frames[0], state = AgentState()
            let stock = try #require(model.stock(for: frame))
            let destination = try #require(model.developDestination)
            let output = OutputSettings()
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            let file = destination.appendingPathComponent("\(frame.name).jpg")
            let original = Data("previous JPEG".utf8)
            try original.write(to: file)
            let source = try #require(SourceStamp.of(file))
            var recipe = Recipe(frame: frame, byteCount: RecipeStore.byteCount(of: frame.url), stock: stock,
                                stockDigest: stock.digest, roll: model.controls, own: FrameControls())
            if sidecar {
                model.manualRecipes[frame.url] = recipe
                recipe.raw.sha256 = try RecipeStore.sha256(of: frame.url)
            }
            recipe.develops = [.init(date: .now, software: "Argent fixture", output: output, file: file.path,
                                     width: 1, height: 1, render: recipe.render, stockDigest: stock.digest,
                                     outputSource: source)]
            if !sidecar { model.manualRecipes[frame.url] = recipe }

            let away = fixture.folder.appendingPathComponent("Away", isDirectory: true)
            try FileManager.default.moveItem(at: destination, to: away)
            let asked = try ask(model, state, [frame])
            let question = try #require(model.agentDevelopQuestion)
            var draft = question.draft
            draft.output = output
            question.updateDraft(draft)
            await question.refreshReplacementWarning()
            let shown = try #require(question.replacementReview)
            #expect(shown.names.isEmpty)
            try FileManager.default.moveItem(at: away, to: destination)
            if sidecar { try RecipeStore.write(recipe, for: frame, library: model.recipeLibrary) }
            question.approve(reviewing: shown.files)

            #expect(state.jobs[asked.id]?.phase == .asked)
            #expect(model.agentDevelopQuestion === question && model.developTask == nil)
            #expect(try Data(contentsOf: file) == original)
            let updated = try #require(question.replacementReview)
            #expect(updated.changed && updated.names == [file.lastPathComponent])
            question.approve(reviewing: shown.files)
            #expect(state.jobs[asked.id]?.phase == .asked && model.developTask == nil)

            question.approve(reviewing: updated.files)
            #expect(state.jobs[asked.id]?.phase == .preparing)
            let task = try #require(model.developTask)
            model.stopDevelop()
            await task.value
        }
    }

    @Test func aFinishedJobWithDifferentSettingsLeavesCommandDAvailable() async throws {
        try await QuickDevelopStateTests.withModel { model, frames, fixture in
            model.showDevelopPage()
            let ordinary = try #require(model.developDestination)
            let frame = frames[0]
            let destination = fixture.folder.appendingPathComponent("Approved", isDirectory: true)
            var output = model.output
            output.format = model.output.format == .tiff16 ? .jpeg : .tiff16
            let file = destination.appendingPathComponent("\(frame.name).\(output.encoding.fileExtension)")
            let report = DevelopReport(frames: frames, outcomes: [.developed(file)] + frames.dropFirst().map { .alreadyDeveloped($0.url) },
                                       destination: destination, capturedOutput: output)

            model.recordDevelop(report, inputs: DevelopInputs(model, frames: report.raws, output: output))

            #expect(model.developPrimary == .develop(count: frames.count))
            let capture = FlagStateTests.capture(model)
            await FlagStateTests.develop(model) { model.developCommand() }
            #expect(capture.last == frames.map(\.url))
            #expect(model.lastDevelop?.destination == ordinary)
        }
    }

    @Test func confirmationExpiresForAChangedOpeningEditOrRaw() async throws {
        try await QuickDevelopStateTests.withModel { model, frames, _ in
            let state = AgentState()
            let changedEdit = try ask(model, state, [frames[0]])
            model.overrides[frames[0].url] = FrameControls(grain: .off)
            model.agentDevelopQuestion?.approve()
            #expect(state.jobs[changedEdit.id]?.phase == .expired && model.developTask == nil)

            let changedRaw = try ask(model, state, [frames[1]])
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)],
                                                  ofItemAtPath: frames[1].url.path)
            model.agentDevelopQuestion?.approve()
            #expect(state.jobs[changedRaw.id]?.phase == .expired && model.developTask == nil)

            let reopened = try ask(model, state, [frames[2]])
            model.manualGeneration = UUID()
            model.agentDevelopQuestion?.approve()
            #expect(state.jobs[reopened.id]?.phase == .expired && state.questions.isEmpty)
            #expect(model.developTask == nil && model.agentDevelopQuestion == nil)
        }
    }

    @Test func aQuestionExpiresAtItsDeadlineAndWhenTheGrantEnds() async throws {
        try await QuickDevelopStateTests.withModel { model, frames, _ in
            let state = AgentState()
            let deadline = try ask(model, state, [frames[0]], ttl: .milliseconds(250))
            let limit = ContinuousClock.now.advanced(by: .seconds(5))
            while state.jobs[deadline.id]?.phase == .asked, .now < limit { try await Task.sleep(for: .milliseconds(40)) }
            #expect(state.jobs[deadline.id]?.phase == .expired && state.questions.isEmpty)

            state.connections[connection] = AgentConnection(id: connection, hostName: "Fixture host")
            let grant = try ask(model, state, [frames[1]]) { () throws(AgentCode) in
                if state.connections[connection] == nil { throw .notAllowed }
            }
            state.connections[connection] = nil
            model.agentDevelopQuestion?.approve()
            #expect(state.jobs[grant.id]?.phase == .expired && state.questions.isEmpty && model.developTask == nil)
        }
    }

    @Test func approvalPreparesAndStopPreservesTheJob() async throws {
        try await QuickDevelopStateTests.withModel { model, frames, _ in
            let state = AgentState(), before = model.output
            let asked = try ask(model, state, [frames[2], frames[0]])
            let question = try #require(model.agentDevelopQuestion)
            var draft = question.draft
            draft.output.quality = (before.quality + 1) % 100
            question.updateDraft(draft)
            question.approve()
            #expect(state.jobs[asked.id]?.phase == .preparing && state.questions.isEmpty)
            #expect(model.developTask != nil && model.output == before)
            let task = try #require(model.developTask)
            model.stopDevelop()
            await task.value
            let job = try #require(state.jobs[asked.id])
            #expect(job.phase == .stopped && job.completed == 0)
            #expect(job.outcomes.map(\.frame) == [frames[0].url, frames[2].url])
            #expect(job.outcomes.allSatisfy { $0.state == .stopped && $0.fileName == nil })
            #expect(model.agentDevelopQuestion == nil && model.output == before)
        }
    }

    @Test func resumeUsesTheStoppedJobsApprovedFolderAndFormat() async throws {
        try await QuickDevelopStateTests.withModel { model, frames, fixture in
            let state = AgentState(), originalOutput = model.output, originalFolder = model.developFolder
            let capture = FlagStateTests.capture(model)
            let asked = try ask(model, state, Array(frames.prefix(2)))
            let question = try #require(model.agentDevelopQuestion)
            var draft = question.draft
            draft.output.format = originalOutput.format == .tiff16 ? .jpeg : .tiff16
            draft.folder.base = fixture.folder.appendingPathComponent("Approved")
            question.updateDraft(draft)

            await FlagStateTests.develop(model) { question.approve() }
            #expect(state.jobs[asked.id]?.phase == .stopped)
            #expect(model.lastDevelop?.destination == draft.folder.destination)
            #expect(model.canPerformDevelopPrimary)
            let detail = try #require(model.developStatus.flatMap(DevelopStatusText.detail))
            #expect(detail.contains(draft.output.format.title) && detail.contains("Approved"))

            await FlagStateTests.develop(model) { model.performDevelopPrimary() }
            #expect(capture.runs.count == 2 && state.questions.isEmpty)
            #expect(capture.last == Array(frames.prefix(2).map(\.url)))
            #expect(model.lastDevelop?.destination == draft.folder.destination)
            #expect(model.runningDevelopSummary.hasPrefix(draft.output.format.title))
            #expect(model.output == originalOutput && model.developFolder == originalFolder)
        }
    }

    @Test func resumeContinuesWithTheApprovedFramesStillInTheRoll() async throws {
        try await QuickDevelopStateTests.withModel { model, frames, fixture in
            let state = AgentState()
            let selected = Array(frames.prefix(2))
            let capture = FlagStateTests.capture(model)
            let asked = try ask(model, state, selected)
            let question = try #require(model.agentDevelopQuestion)
            question.chooseFolder(fixture.folder.appendingPathComponent("Approved"))
            await FlagStateTests.develop(model) { question.approve() }
            #expect(state.jobs[asked.id]?.phase == .stopped)

            model.dropFrames([selected[0].url])
            #expect(model.canPerformDevelopPrimary)
            await FlagStateTests.develop(model) { model.performDevelopPrimary() }
            #expect(capture.runs.count == 2)
            #expect(capture.last == [selected[1].url])
            #expect(state.jobs[asked.id]?.phase == .stopped)

            model.dropFrames([selected[1].url])
            #expect(model.developPrimary == .develop(count: frames.count - 2))
        }
    }

    @Test(arguments: [false, true]) func continuingAnUnfinishedJobAsksBeforeReplacingAReturnedOutput(retry: Bool) async throws {
        try await QuickDevelopStateTests.withModel { model, frames, fixture in
            let state = AgentState(), frame = frames[0]
            let destination = try #require(model.developDestination)
            let stock = try #require(model.stock(for: frame))
            let output = OutputSettings()
            let file = destination.appendingPathComponent("\(frame.name).jpg")
            let original = Data("previous JPEG".utf8)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            try original.write(to: file)
            let source = try #require(SourceStamp.of(file))
            var recipe = Recipe(frame: frame, byteCount: RecipeStore.byteCount(of: frame.url), stock: stock,
                                stockDigest: stock.digest, roll: model.controls, own: FrameControls())
            recipe.develops = [.init(date: .now, software: "Argent fixture", output: output, file: file.path,
                                     width: 1, height: 1, render: recipe.render, stockDigest: stock.digest,
                                     outputSource: source)]
            model.manualRecipes[frame.url] = recipe
            let away = fixture.folder.appendingPathComponent("Away", isDirectory: true)
            try FileManager.default.moveItem(at: destination, to: away)

            let asked = try ask(model, state, [frame])
            let question = try #require(model.agentDevelopQuestion)
            var draft = question.draft
            draft.output = output
            draft.output.quality -= 8
            question.updateDraft(draft)
            await question.refreshReplacementWarning()
            let shown = try #require(question.replacementReview)
            #expect(shown.files.isEmpty)
            let capture = FlagStateTests.capture(model)
            await FlagStateTests.develop(model) { question.approve(reviewing: shown.files) }
            #expect(state.jobs[asked.id]?.phase == .stopped)
            let stopped = try #require(model.lastDevelop)
            #expect(stopped.wasStopped && stopped.files.isEmpty)
            if retry {
                let approval = try #require(model.stoppedAgentDevelop)
                let failed = DevelopReport(frames: [frame], outcomes: [.failed("Output changed")],
                                           destination: destination, capturedOutput: draft.output)
                model.recordDevelop(failed, inputs: DevelopInputs(model, frames: failed.raws, output: draft.output),
                                    approval: approval)
            }
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: away, to: destination)

            model.showDevelopPage()
            let unfinished = try #require(model.lastDevelop)
            #expect(model.developPrimary == .resume(unfinished))
            await FlagStateTests.develop(model) {
                if retry { model.develop(resuming: nil) } else { model.performDevelopPrimary() }
            }
            #expect(capture.runs.count == 1)
            #expect(model.lastDevelop == unfinished)
            #expect(SourceStamp.of(file) == source)
            #expect(try Data(contentsOf: file) == original)

            let reapproval = try #require(model.agentDevelopQuestion)
            let updated = try #require(reapproval.replacementReview)
            #expect(reapproval.isResume && reapproval.isPresented && state.questions.first?.id == reapproval.id)
            #expect(updated.changed && updated.files == [file: source])
            question.approve(reviewing: shown.files)
            reapproval.approve(reviewing: shown.files)
            #expect(model.agentDevelopQuestion === reapproval && model.developTask == nil)

            await FlagStateTests.develop(model) { reapproval.approve(reviewing: updated.files) }
            #expect(capture.runs.count == 2 && state.questions.isEmpty)
            #expect(model.stoppedAgentDevelop?.replacementVersions == updated.files)
            #expect(state.jobs[asked.id]?.phase == .stopped)
        }
    }

    @Test func aStoppedApprovalDoesNotOutliveItsOpening() async throws {
        try await QuickDevelopStateTests.withModel { model, frames, fixture in
            let state = AgentState()
            let capture = FlagStateTests.capture(model)
            let asked = try ask(model, state, [frames[0]])
            let question = try #require(model.agentDevelopQuestion)
            await FlagStateTests.develop(model) { question.approve() }
            let stopped = try #require(model.lastDevelop)
            #expect(stopped.wasStopped && state.jobs[asked.id]?.phase == .stopped)
            let oldApproval = try #require(model.stoppedAgentDevelop)

            let relaunched = FlagStateTests.model(fixture), relaunchGate = MeasurementGate()
            _ = try await FlagStateTests.open(fixture, in: relaunched, through: relaunchGate)
            defer { AutoDecisionStateTests.close(relaunched, relaunchGate) }
            let relaunchRuns = FlagStateTests.capture(relaunched)
            #expect(relaunched.lastDevelop == nil && relaunched.stoppedAgentDevelop == nil)
            await FlagStateTests.develop(relaunched) { relaunched.develop(resuming: stopped) }
            #expect(relaunchRuns.runs.isEmpty && relaunched.lastDevelop == nil)

            let resetGate = MeasurementGate()
            _ = try await FlagStateTests.open(fixture, in: model, through: resetGate)
            defer { AutoDecisionStateTests.close(model, resetGate) }
            #expect(model.lastDevelop == nil && model.stoppedAgentDevelop == nil)
            await FlagStateTests.develop(model) { model.develop(resuming: stopped) }
            #expect(capture.runs.count == 1 && model.lastDevelop == nil && state.questions.isEmpty)

            model.lastDevelop = stopped
            model.stoppedAgentDevelop = oldApproval
            #expect(model.developPrimary == .develop(count: model.shownFrames.count))
            #expect(!model.canResumeDevelop(stopped))
            await FlagStateTests.develop(model) { model.develop(resuming: stopped) }
            model.startDevelop(ApprovedAgentDevelop(question: question, resume: oldApproval))
            #expect(model.developTask == nil)
            #expect(capture.runs.count == 1 && state.questions.isEmpty)
        }
    }

    @Test func anOrdinaryDevelopRemembersTheFolderOfAReusedJobFile() async throws {
        let result = try await reuseJobFile(remembersDestination: true)
        #expect(result.destination?.path == result.outputFolder.path)
    }

    @Test func aJobReusingAnotherJobsFileKeepsTheFolderLocal() async throws {
        let result = try await reuseJobFile(remembersDestination: false)
        #expect(result.destination == nil)
    }

    private func reuseJobFile(remembersDestination: Bool) async throws -> (destination: URL?, outputFolder: URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let outputFolder = folder.appendingPathComponent("Job", isDirectory: true)
        try FileManager.default.createDirectory(at: outputFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let raw = folder.appendingPathComponent("Frame.ARW"), file = outputFolder.appendingPathComponent("Frame.jpg")
        try Data("synthetic raw".utf8).write(to: raw)
        try Data("already developed".utf8).write(to: file)
        let frame = Frame(id: 0, url: raw, info: ARWFrameInfo())
        let stock = Stock(id: "resume", displayName: "Resume", status: "synthetic", boxSpeed: 400, densityRange: 2.5,
                          exposurePerUnit: SIMD3(0.8, 0.85, 0.8), negative: LUT3D.identity(size: 5), print: LUT3D.identity(size: 5))
        let output = OutputSettings()
        var recipe = Recipe(frame: frame, byteCount: RecipeStore.byteCount(of: raw), stock: stock, stockDigest: stock.digest,
                            roll: RollControls(), own: FrameControls(), grain: output.grain)
        recipe.raw.sha256 = try RecipeStore.sha256(of: raw)
        let pins = DecodePins(version: DecodePins.currentVersion, decoderVersion: AppleRawDecoder.pinnedDecoderVersion,
                              baselineExposure: 0, shadowBias: 0, sharpness: 0, boost: 0, boostShadow: 0,
                              gamutMapping: false, highlightRecovery: true, extendedDynamicRange: 1,
                              neutralChromaticity: .init(x: 0.33, y: 0.35), moireReduction: nil, contrast: 0, detail: 0,
                              anchorDecodedMidTone: 0.08, anchorVersion: "1", exposureGainStops: 1,
                              luminanceNoiseReduction: 0.4, colorNoiseReduction: 0.5, lensCorrection: true,
                              scale: 1, draftMode: false)
        let source = try #require(SourceStamp.of(file))
        recipe.develops = [.init(date: Date(timeIntervalSince1970: 100), software: "Argent fixture", output: output,
                                 file: file.path, width: 1, height: 1, render: recipe.render, decode: pins,
                                 stockDigest: stock.digest, renderVersion: RenderGraph.version(for: recipe.render.settings),
                                 outputSource: source, remembersDestination: false)]
        let library = folder.appendingPathComponent("Recipes"), digests = SourceDigests(settle: 0)
        let writer = RecipeWriter(digests: digests)
        recipe = try await writer.mergeExport(recipe: recipe, for: frame, library: library)
        #expect(RestoredRoll(frames: [frame], recipes: [recipe]).destination == nil)
        let developer = try RollDeveloper(stocks: [stock], software: "Argent fixture", library: library, digests: digests,
                                          decoderChoices: DecoderChoices(route: .apple), recipeWriter: writer)
        let outcomes = await developer.develop([.init(frame: frame, recipe: recipe)], to: outputFolder,
                                                output: output, remembersDestination: remembersDestination)
        #expect(outcomes == [.alreadyDeveloped(file)])
        #expect(SourceStamp.of(file) == source)
        let onDisk = try Recipe.decodeStrict(Data(contentsOf: RecipeStore.besideRaw(raw)))
        return (RestoredRoll(frames: [frame], recipes: [onDisk]).destination, outputFolder)
    }

    @Test(arguments: [1, Recipe.keptDevelops]) func onlyOrdinaryReceiptsRestoreTheRollDestination(jobCount: Int) async throws {
        try await QuickDevelopStateTests.withModel { model, frames, fixture in
            let capture = FlagStateTests.capture(model)
            let frame = frames[0]
            await FlagStateTests.develop(model) { model.developFrame(frame) }
            var recipe = try #require(capture.runs.last?.first?.recipe)
            let original = fixture.folder.appendingPathComponent("Original", isDirectory: true)
            let elsewhere = fixture.folder.appendingPathComponent("Job", isDirectory: true)
            let ordinary = Recipe.Develop(date: Date(timeIntervalSince1970: 100), software: "Argent fixture",
                                          output: OutputSettings(), file: original.appendingPathComponent("frame.jpg").path,
                                          width: 1200, height: 800, render: recipe.render, stockDigest: recipe.stock.digest)
            recipe.develops = [ordinary]
            let legacyBytes = try recipe.encoded()
            #expect(!String(decoding: legacyBytes, as: UTF8.self).contains("remembersDestination"))
            let legacy = try Recipe.decodeStrict(legacyBytes)
            #expect(try legacy.encoded() == legacyBytes)
            #expect(legacy.develops.first?.remembersDestination == nil)
            #expect(RestoredRoll(frames: [frame], recipes: [legacy]).destination?.path == original.path)

            let jobReceipts = (1...jobCount).map { index in
                var receipt = ordinary
                receipt.date = Date(timeIntervalSince1970: 200 + Double(index))
                receipt.file = elsewhere.appendingPathComponent("frame.jpg").path
                receipt.remembersDestination = false
                return receipt
            }
            recipe.develops = RecipeWriter.mergedDevelops([ordinary], jobReceipts)
            let mixed = try Recipe.decodeStrict(recipe.encoded(), readerVersion: legacy.version)
            #expect(mixed.version == legacy.version && mixed.requiredVersion == legacy.requiredVersion)
            #expect(mixed.develops.last?.remembersDestination == false)
            let retainedOrdinaryFolder = jobCount == Recipe.keptDevelops ? nil : original.path
            #expect(RestoredRoll(frames: [frame], recipes: [mixed]).destination?.path == retainedOrdinaryFolder)

            recipe.develops = jobReceipts
            #expect(RestoredRoll(frames: [frame], recipes: [recipe]).destination == nil)
        }
    }

    @Test func completedOutcomesKeepWrittenAndReusedNamesAndFixedReasons() async throws {
        try await QuickDevelopStateTests.withModel { model, frames, fixture in
            let state = AgentState()
            let folder = fixture.folder.appendingPathComponent("Export")
            let written = folder.appendingPathComponent("first.jpg"), reused = folder.appendingPathComponent("next.jpg")
            let receiptFailed = AgentDevelopJob.Outcome(frame: frames[0].url, outcome: .failed("raw error at \(written.path)"),
                                                       fileWithFailedReceipt: written)
            var result = AgentDevelopJob(id: UUID(), connectionID: connection, openingID: model.manualGeneration, total: 2)
            result.finish([receiptFailed, .init(frame: frames[1].url, outcome: .alreadyDeveloped(reused))])
            #expect(result.phase == .done && result.completed == 2)
            #expect(result.outcomes.map(\.state) == [.written, .alreadyDeveloped])
            #expect(result.outcomes.map(\.fileName) == ["first.jpg", "next.jpg"])
            #expect(result.outcomes.map(\.reason) == ["receipt_save_failed", nil])

            let occupied = fixture.folder.appendingPathComponent("Occupied")
            try Data().write(to: occupied)
            model.chooseDestination(occupied)
            let failed = try ask(model, state, [frames[2]])
            var observedRunning = false
            model.observeDevelopJobs = { _ in observedRunning = state.jobs[failed.id]?.phase == .running }
            model.agentDevelopQuestion?.approve()
            await model.developTask?.value
            #expect(observedRunning)
            let failure = try #require(state.jobs[failed.id])
            #expect(failure.phase == .failed && failure.completed == 1)
            #expect(failure.outcomes.first?.reason == "develop_failed" && failure.outcomes.first?.fileName == nil)
        }
    }

    @Test func manualFlushStillFinishesAnOpenGesture() async throws {
        try await QuickDevelopStateTests.withModel { model, frames, _ in
            model.beginManualGesture(for: frames[0])
            #expect(model.manualGestures[frames[0].url] != nil)
            try await model.flushManualSaves()
            #expect(model.manualGestures.isEmpty)
        }
    }

    @Test func aGestureOpenedDuringAValidatedFlushStaysOpen() async throws {
        try await QuickDevelopStateTests.withModel { model, frames, _ in
            let frame = frames[0]
            model.manualSaveTasks[frame.url] = Task { model.beginManualGesture(for: frame) }
            do {
                try await model.flushManualSaves {
                    if model.hasDevelopGesture { throw AgentDevelopPreparation.expired }
                }
                Issue.record("The guarded flush should expire")
            } catch AgentDevelopPreparation.expired {
                #expect(model.manualGestures[frame.url] != nil)
            }
            model.manualSaveTasks[frame.url] = nil
            model.endManualGesture(for: frame)
        }
    }
}

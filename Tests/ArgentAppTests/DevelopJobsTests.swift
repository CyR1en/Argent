import ArgentAgent
import ArgentRoll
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

            var allowed = true
            let grant = try ask(model, state, [frames[1]]) { () throws(AgentCode) in
                if !allowed { throw .notAllowed }
            }
            allowed = false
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

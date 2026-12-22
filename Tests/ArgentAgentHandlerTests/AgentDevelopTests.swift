@testable import ArgentAgent
@testable import ArgentApp
import ArgentRoll
import ArgentTestSupport
import Foundation
import Testing

@MainActor
@Suite(.serialized)
struct AgentDevelopTests {
    @Test(arguments: ["named", "shown", "flagged"])
    func freezesTheSelectedFramesInCaptureOrder(scope: String) async throws {
        try await withRoll { fixture, model, service in
            let frames = try #require(model.roll).frames
            let flagged = [frames[1], frames[4]]
            model.setFlag(true, for: flagged)
            model.flagFilter = .unflagged
            model.showDevelopPage()
            let connection = try await grant(service)
            let expected = scope == "shown" ? frames.filter { !flagged.contains($0) } : flagged
            var target: AgentObject = ["scope": .string(scope)]
            if scope == "named" {
                target["frames"] = .array(try flagged.reversed().map { frame in
                    try #require(service.state.references.reference(for: frame, in: model)).value
                })
            }

            let call = AgentCall(tool: "develop", arguments: ["target": .object(target)])
            let result = try #require(await service.dispatch(call, from: connection, stage: .three))
            let id = try jobID(result)
            let question = try #require(model.agentDevelopQuestion)
            #expect(question.id == id && question.requester == "Fixture host")
            #expect(question.snapshot.frames == expected)
            #expect(model.workspacePage == .develop && model.flagFilter == .unflagged)
            #expect(model.developTask == nil && model.lastDevelop == nil)
            #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("Output").path))

            model.flagFilter = .all
            model.setFlag(true, for: frames[0])
            question.expireIfNeeded()
            #expect(question.snapshot.frames == expected && question.isAsked)
            let polled = try #require(await poll(id, service, connection))
            #expect(polled.fields["state"] == .string("asked"))
            #expect(polled.fields["total"] == .integer(Int64(expected.count)))
            #expect(polled.fields["outcomes"] == .array([]))

            question.decline()
            #expect(await poll(id, service, connection)?.fields["state"] == .string("declined"))
            #expect(model.developTask == nil && model.lastDevelop == nil)
        }
    }

    @Test func anAskRequiresChangeEditsAndBusyRevealsOnlyTheOwnersJob() async throws {
        try await withRoll { _, model, service in
            let viewer = try await grant(service, edits: false)
            let owner = try await grant(service)
            let other = try await grant(service)
            #expect(await ask(service, viewer)?.code == .notAllowed)
            #expect(model.agentDevelopQuestion == nil)

            model.askToDevelop(Array(try #require(model.roll).frames.prefix(1)))
            #expect(model.quickDevelop != nil)
            let local = try #require(await ask(service, owner))
            #expect(local.code == .busy && local.fields["job_id"] == nil)
            model.cancelQuickDevelop()

            model.showDevelopPage()
            let id = try jobID(#require(await ask(service, owner)))
            #expect(model.agentDevelopQuestion?.isPresented == true)
            #expect(model.isSheetShown && !model.isAskingToDevelop)
            for connection in [owner, other] {
                let busy = try #require(await ask(service, connection))
                #expect(busy.code == .busy)
                #expect(busy.fields["job_id"] == (connection == owner ? .string(id.uuidString) : nil))
            }
            #expect(await poll(id, service, other)?.code == .jobUnknown)
            #expect(await poll(id, service, viewer)?.code == .jobUnknown)
            #expect(await ask(service, viewer)?.code == .notAllowed)
            #expect(model.developTask == nil && service.state.jobs.count == 1)
        }
    }

    @Test func developQueuesOnSettingsAndBehindASheetWhileOtherWritesStayBlocked() async throws {
        try await withRoll { _, model, service in
            let connection = try await grant(service)
            let write = AgentCall(tool: "adjust_frames")
            model.showWorkspacePage(.settings)
            #expect(await service.dispatch(write, from: connection, stage: .three)?.code == .appBusy)
            let id = try jobID(#require(await ask(service, connection)))
            let question = try #require(model.agentDevelopQuestion)
            #expect(question.id == id && question.isPresented && model.workspacePage == .settings)
            question.decline()

            model.showWorkspacePage(.roll)
            model.maskModels.show()
            #expect(await service.dispatch(write, from: connection, stage: .three)?.code == .appBusy)
            let behindSheet = try jobID(#require(await ask(service, connection)))
            let queued = try #require(model.agentDevelopQuestion)
            #expect(queued.id == behindSheet && queued.isAsked && !queued.isPresented)
            model.maskModels.close()
            queued.expireIfNeeded()
            #expect(queued.isPresented && model.developTask == nil)
        }
    }

    @Test(arguments: [false, true])
    func developWaitsForRestorationBeforeAsking(startsDuringPreparation: Bool) async throws {
        try await withRoll { _, model, service in
            let connection = try await grant(service)
            let call = AgentCall(tool: "develop", arguments: ["target": .object(["scope": .string("shown")])])
            let output = model.developFolder.base
            var preparations = 0
            let handler = AgentToolHandler("develop") { call, context in
                preparations += 1
                if startsDuringPreparation && preparations == 1 { model.isRestoringManual = true }
                return try await AgentToolHandler.develop.run(call, context)
            }

            model.isRestoringManual = !startsDuringPreparation
            defer { model.isRestoringManual = false }
            let refused = try #require(await service.dispatch(call, from: connection, stage: .three, handler: handler))
            #expect(refused.code == .notReady)
            let advice = "Argent is restoring the roll's recipes. Call status until busy clears, then try again."
            #expect(refused.fields["next"] == .string(advice))
            #expect(preparations == (startsDuringPreparation ? 1 : 0))
            #expect(model.agentDevelopQuestion == nil && model.developTask == nil)
            #expect(service.state.jobs.isEmpty && service.state.questions.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: output.path))

            model.isRestoringManual = false
            let accepted = try #require(await service.dispatch(call, from: connection, stage: .three, handler: handler))
            let id = try jobID(accepted)
            #expect(model.agentDevelopQuestion?.id == id && model.developTask == nil)
            #expect(!FileManager.default.fileExists(atPath: output.path))
        }
    }

    @Test func developDoesNotAcceptForeignOrStaleTargets() async throws {
        try await withRoll { _, model, service in
            let connection = try await grant(service)

            let frame = try #require(model.roll?.frames.first)
            try await Task.sleep(for: .milliseconds(2100))
            let raw = try SourceDigests.shared.digest(of: frame.url)
            try #require(SourceDigests.shared.known(frame.url) != nil)
            let reference = try #require(service.state.references.reference(for: frame, in: model))
            #expect(reference.revision != nil)
            model.manualEdits[frame.url] = try agentTestEdit(raw.sha256, exposure: 1.5)

            let stale = try #require(await ask(service, connection, scope: "named", frames: [reference.value]))
            #expect(stale.code == .editChanged && stale.fields["reference"] == reference.value)
            let unidentified = AgentFrameReference(openingID: reference.openingID, frameID: UUID())
            #expect(await ask(service, connection, scope: "named", frames: [unidentified.value])?.code == .unknownReference)
            let foreign = AgentFrameReference(openingID: UUID(), frameID: reference.frameID)
            #expect(await ask(service, connection, scope: "named", frames: [foreign.value])?.code == .rollChanged)
            #expect(await ask(service, connection, scope: "flagged")?.code == .invalidArguments)
            #expect(await ask(service, connection, scope: "named", frames: [])?.code == .invalidArguments)
            #expect(await ask(service, connection, scope: "shown", frames: [reference.value])?.code == .invalidArguments)
            let output = AgentCall(tool: "develop", arguments: ["target": .object(["scope": .string("shown")]),
                                                              "folder": .string("forbidden")])
            #expect(await service.dispatch(output, from: connection, stage: .three)?.code == .invalidArguments)
            #expect(model.agentDevelopQuestion == nil && service.state.jobs.isEmpty)
        }
    }

    @Test func aSuggestedOutputFillsInTheQuestionAndLeavesThePersonsOwnSettings() async throws {
        try await withRoll { _, model, service in
            model.output = OutputSettings(format: .heic, size: .instagramFeed, space: .displayP3, grain: .off, quality: 71, halation: 40)
            let output = model.output, folder = model.developFolder
            let connection = try await grant(service)
            _ = try jobID(#require(await ask(service, connection, output: [
                "format": .string("jpeg"), "long_edge_px": .integer(1600), "subfolder": .string("Instagram"),
            ])))
            let question = try #require(model.agentDevelopQuestion)
            var expected = output
            expected.format = .jpeg
            expected.size = .custom(try #require(OutputSettings.Size.LongEdge(1600)))
            #expect(question.draft.output == expected)
            #expect(question.draft.folder.destination == folder.base.appendingPathComponent("Instagram", isDirectory: true))
            #expect(question.suggestion == "JPEG · 1600 px long edge · Subfolder “Instagram”")

            var changed = question.draft
            changed.output.size = .full
            changed.folder.usesSubfolder = false
            question.updateDraft(changed)
            #expect(question.draft.output.size == .full && question.draft.folder.destination == folder.base)
            #expect(question.suggestion == "JPEG · 1600 px long edge · Subfolder “Instagram”")
            #expect(model.output == output && model.developFolder == folder)
            question.decline()

            _ = try jobID(#require(await ask(service, connection, output: [
                "long_edge_px": .null, "quality": .integer(90), "color_space": .string("adobeRGB"),
            ])))
            let second = try #require(model.agentDevelopQuestion)
            expected = output
            expected.size = .full
            expected.quality = 90
            expected.space = .adobeRGB
            #expect(second.draft.output == expected && second.draft.folder == folder)
            second.decline()

            _ = try jobID(#require(await ask(service, connection)))
            #expect(model.agentDevelopQuestion?.suggestion == nil)
            #expect(model.agentDevelopQuestion?.draft.output == output)
        }
    }

    @Test func aSuggestedOutputIsRefusedByItsOwnField() async throws {
        try await withRoll { _, model, service in
            let connection = try await grant(service)
            func refuse(_ output: AgentObject, _ code: AgentCode, _ field: String) async throws -> String {
                let result = try #require(await ask(service, connection, output: output))
                #expect(result.code == code, "\(output)")
                #expect(result.fields["field"] == .string(field), "\(output)")
                return try agentTestString(result.fields["next"])
            }
            let long = String(repeating: "n", count: AgentCatalogue.resultLabelMaximum + 1)
            for name in ["", " ", ".", "..", ".hidden", "a/b", "../up", "a:b", "a\\b", " padded", "line\nbreak", "flip\u{202E}gpj", "nul\0", long] {
                let next = try await refuse(["subfolder": .string(name)], .invalidArguments, "output.subfolder")
                #expect(next.contains("one folder name"))
            }
            #expect(try await refuse(["format": .string("tiff16"), "quality": .integer(90)], .invalidArguments, "output.quality")
                .contains("TIFF has no quality"))
            _ = try await refuse(["format": .string("png")], .invalidArguments, "output.format")
            _ = try await refuse(["color_space": .string("srgb")], .invalidArguments, "output.color_space")
            _ = try await refuse(["quality": .integer(101)], .outOfRange, "output.quality")
            _ = try await refuse(["quality": .number(90.5)], .invalidArguments, "output.quality")
            _ = try await refuse(["long_edge_px": .integer(0)], .outOfRange, "output.long_edge_px")
            _ = try await refuse(["long_edge_px": .integer(16_385)], .outOfRange, "output.long_edge_px")
            #expect(await ask(service, connection, output: ["folder": .string("/tmp")])?.code == .invalidArguments)
            let schema = try #require(AgentCatalogue.tools(at: .three).first { $0.name == "develop" }).inputSchema.json(at: .three)
            let folder = MCPValidation.validate(.object(["target": .object(["scope": .string("shown")]),
                                                         "output": .object(["folder": .string("/tmp")])]), against: schema)
            #expect(folder?.field == "arguments.output.folder")
            _ = try await refuse([:], .invalidArguments, "output")
            #expect(model.agentDevelopQuestion == nil && service.state.jobs.isEmpty)
        }
    }

    @Test func aDevelopNamesTheFolderThatHoldsItsFilesAndNeverItsPath() async throws {
        try await withRoll { fixture, model, service in
            let connection = try await grant(service)
            let opening = try #require(service.state.openingID), frame = try #require(model.roll?.frames.first)
            let parent = fixture.root.appendingPathComponent("Private Client", isDirectory: true)
            let account = RollModel.userHome.lastPathComponent
            @MainActor func folderName(_ destination: URL?, _ outcome: AgentDevelopJob.Outcome) async throws -> AgentValue? {
                let id = UUID()
                service.state.jobs[id] = AgentDevelopJob(id: id, connectionID: connection, openingID: opening, total: 1,
                                                        phase: .done, completed: 1, outcomes: [outcome], destination: destination)
                let result = try #require(await poll(id, service, connection))
                let wire = String(decoding: try JSONEncoder().encode(result.fields), as: UTF8.self)
                #expect(!wire.contains("Private Client") && !wire.contains(fixture.root.lastPathComponent))
                #expect(!wire.contains(account))
                return result.fields["folder_name"]
            }
            let written = AgentDevelopJob.Outcome(frame: frame.url, outcome: .developed(parent.appendingPathComponent("Instagram/A.jpg")))
            #expect(try await folderName(parent.appendingPathComponent("Instagram", isDirectory: true), written) == .string("Instagram"))
            #expect(try await folderName(parent.appendingPathComponent("Two\nlines"), written) == .string("Two lines"))
            #expect(try await folderName(RollModel.userHome, written) == nil)
            #expect(try await folderName(URL(fileURLWithPath: "/"), written) == nil)
            #expect(try await folderName(nil, written) == nil)
            #expect(try await folderName(parent.appendingPathComponent("Instagram"), .init(frame: frame.url, outcome: .stopped)) == nil)
        }
    }

    @Test func anUnansweredAskExpiresWhenTheSwitchOrOpeningChanges() async throws {
        try await withRoll { fixture, model, service in
            let connection = try await grant(service)
            let id = try jobID(#require(await ask(service, connection)))
            let question = try #require(model.agentDevelopQuestion)
            try service.setEnabled(false)
            question.approve()
            #expect(service.state.jobs[id]?.phase == .expired && model.developTask == nil)
            #expect(await poll(id, service, connection)?.code == .agentsOff)

            try service.setEnabled(true)
            let second = try await grant(service)
            let secondID = try jobID(#require(await ask(service, second)))
            let previous = try #require(model.agentDevelopQuestion)
            await model.open(fixture.duplicateNamesRoll)
            previous.approve()
            #expect(service.state.jobs[secondID]?.phase == .expired && model.developTask == nil)
            await model.manualRestoreTask?.value
            let third = try await grant(service)
            #expect(await poll(secondID, service, third)?.code == .jobUnknown)
        }
    }

    @Test func anApprovedAskSurvivesDisconnectAndStopsThroughTheNativeAction() async throws {
        try await withRoll { _, model, service in
            let connection = try await grant(service)
            let id = try jobID(#require(await ask(service, connection)))
            let question = try #require(model.agentDevelopQuestion)
            await question.refreshReplacementWarning()
            let review = try #require(question.replacementReview)
            question.approve(reviewing: review.files)
            #expect(service.state.jobs[id]?.phase == .preparing)
            #expect(service.state.jobs[id]?.destination == question.draft.folder.destination)
            let task = try #require(model.developTask)
            service.disconnect(connection)
            #expect(model.developTask != nil && service.state.jobs[id]?.phase == .preparing)
            model.stopDevelop()
            await task.value
            #expect(service.state.jobs[id]?.phase == .stopped)
            #expect(await poll(id, service, connection)?.code == .notAllowed)
        }
    }

    @Test(arguments: ["asked", "declined", "expired", "preparing", "running", "done", "stopped", "failed"])
    func reportsEveryPhaseAndOnlyAllowedOutcomeFields(phase: String) async throws {
        try await withRoll { fixture, model, service in
            let connection = try await grant(service)
            let opening = try #require(service.state.openingID)
            let frames = try #require(model.roll).frames
            let state = try #require(AgentDevelopJob.Phase(rawValue: phase))
            let id = UUID()
            let written = fixture.root.appendingPathComponent("Written\n" + String(repeating: "x", count: 160) + ".jpg")
            let reused = fixture.root.appendingPathComponent("Reused.jpg")
            let completed: [AgentDevelopJob.Outcome] = [
                .init(frame: frames[0].url, outcome: .failed("private output: \(written.path)"), fileWithFailedReceipt: written),
                .init(frame: frames[1].url, outcome: .alreadyDeveloped(reused)),
            ]
            let outcomes: [AgentDevelopJob.Outcome] = switch state {
            case .running: [completed[1]]
            case .done: Array(completed.reversed())
            case .stopped: [completed[0], .init(frame: frames[1].url, outcome: .stopped)]
            case .failed: [.init(frame: frames[0].url, outcome: .failed("IO error at \(fixture.root.path)"))]
            default: []
            }
            let count = outcomes.count { $0.state != .stopped }
            service.state.jobs[id] = AgentDevelopJob(id: id, connectionID: connection, openingID: opening, total: 2,
                                                    phase: state, completed: count, outcomes: outcomes)

            let result = try #require(await poll(id, service, connection))
            #expect(result.code == nil && result.pictures.isEmpty)
            #expect(result.fields["job_id"] == .string(id.uuidString) && result.fields["state"] == .string(phase))
            #expect(result.fields["completed"] == .integer(Int64(count)) && result.fields["total"] == .integer(2))
            guard case .array(let rows) = result.fields["outcomes"] else { throw AgentCode.internalError }
            #expect(rows.count == outcomes.count)
            let expected = outcomes.sorted { $0.frame == frames[0].url && $1.frame != frames[0].url }
            for (value, outcome) in zip(rows, expected) {
                let row = try agentTestObject(value)
                let frame = try #require(frames.first { $0.url == outcome.frame })
                var reference = try #require(service.state.references.reference(for: frame, in: model))
                reference.revision = nil
                #expect(row["reference"] == reference.value)
                #expect(row["state"] == .string(outcome.state.rawValue))
                #expect(row["reason"] == outcome.reason.map(AgentValue.string))
                let label = outcome.fileName.map { AgentResultBuilder.label($0) }
                #expect(row["file_name"] == label)
            }
            let wire = String(decoding: try JSONEncoder().encode(result.fields), as: UTF8.self)
            #expect(!wire.contains(fixture.root.path) && !wire.contains("IO error") && !wire.contains("capture_time"))
            let tool = try #require(AgentCatalogue.tools(at: .three).first { $0.name == "develop_status" })
            #expect(MCPValidation.validatesToolOutput(result.fields, against: tool.outputSchema.json(at: .three)))
        }
    }

    @Test func theLargestJobCanReportTheLongestFileNamesOverTheChannel() throws {
        let tool = try #require(AgentCatalogue.tools(at: .three).first { $0.name == "develop_status" })
        let count = AgentCatalogue.developFrameLimit
        let opening = UUID()
        let label = String(repeating: "📷", count: AgentCatalogue.resultLabelMaximum)
        let outcomes = (0..<count).map { _ in
            AgentValue.object([
                "reference": AgentFrameReference(openingID: opening, frameID: UUID()).value,
                "state": .string("written"), "reason": .string("receipt_save_failed"), "file_name": .string(label),
            ])
        }
        let fields: AgentObject = [
            "job_id": .string(UUID().uuidString), "state": .string("done"), "completed": .integer(Int64(count)),
            "total": .integer(Int64(count)), "outcomes": .array(outcomes),
        ]
        #expect(MCPValidation.validatesToolOutput(fields, against: tool.outputSchema.json(at: .three)))
        let packet = ChannelPacket(replyTo: UUID(), result: AgentToolResult(fields: fields))
        let encoded = try ChannelFraming.encode(packet)
        #expect(try ChannelFraming.decode(encoded) == packet)
    }

    @Test(arguments: ["shown", "flagged"])
    func rollSelectorsRefuseMoreFramesThanAJobCanReport(scope: String) async throws {
        try await withRoll(overCapacity: true) { _, model, service in
            let frames = try #require(model.roll).frames
            #expect(frames.count == 257)
            if scope == "flagged" {
                model.setFlag(true, for: frames)
                #expect(model.flaggedCount == 257)
            }
            let connection = try await grant(service)
            let refused = try #require(await ask(service, connection, scope: scope))
            #expect(refused.code == .tooLarge)
            #expect(refused.fields["field"] == .string("target"))
            #expect(model.agentDevelopQuestion == nil && service.state.jobs.isEmpty)
        }
    }

    @Test func namedSelectorReportsItsLimitAtMCPAdmission() throws {
        let descriptor = try #require(AgentCatalogue.tools(at: .three).first { $0.name == "develop" })
        let opening = UUID()
        let frames = (0..<257).map { _ in
            AgentFrameReference(openingID: opening, frameID: UUID()).value
        }
        let arguments: AgentValue = .object(["target": .object(["scope": .string("named"), "frames": .array(frames)])])
        let refused = try #require(MCPValidation.validate(arguments, against: descriptor.inputSchema.json(at: .three)))
        #expect(refused.result.code == .tooLarge)
        #expect(refused.result.fields["field"] == .string("arguments.target.frames"))
        #expect(refused.result.fields["limit"] == .integer(256))
    }

    private func withRoll(overCapacity: Bool = false,
                          _ run: (AgentFixtureRoll, RollModel, AgentService) async throws -> Void) async throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        if overCapacity {
            let original = fixture.roll.appendingPathComponent("DSC00008.ARW")
            for index in 8..<257 {
                try FileManager.default.copyItem(at: original, to: fixture.roll.appendingPathComponent("Extra\(index).ARW"))
            }
        }
        let container = try agentTestContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let model = agentFixtureModel(fixture)
        await model.open(fixture.roll)
        await model.manualRestoreTask?.value
        model.chooseDestination(fixture.root.appendingPathComponent("Output", isDirectory: true))
        let service = AgentService(container: container)
        service.start(for: model)
        do {
            try service.setEnabled(true)
            try await run(fixture, model, service)
        } catch {
            model.agentDevelopQuestion?.decline()
            await service.stop()
            throw error
        }
        model.agentDevelopQuestion?.decline()
        await service.stop()
    }

    private func grant(_ service: AgentService, edits: Bool = true) async throws -> UUID {
        let connection = service.state.connect(hostName: "Fixture host")
        let status = await service.dispatch(AgentCall(tool: "status"), from: connection)
        try #require(status?.code == .waitingForPerson)
        let opening = try #require(service.state.openingID)
        try #require(service.allow(connection, opening: opening, changeEdits: edits, seePreviews: false))
        return connection
    }

    private func ask(_ service: AgentService, _ connection: UUID, scope: String = "shown",
                     frames: [AgentValue]? = nil, output: AgentObject? = nil) async -> AgentToolResult? {
        var target: AgentObject = ["scope": .string(scope)]
        target["frames"] = frames.map(AgentValue.array)
        var arguments: AgentObject = ["target": .object(target)]
        arguments["output"] = output.map(AgentValue.object)
        return await service.dispatch(AgentCall(tool: "develop", arguments: arguments), from: connection, stage: .three)
    }

    private func poll(_ id: UUID, _ service: AgentService, _ connection: UUID) async -> AgentToolResult? {
        await service.dispatch(AgentCall(tool: "develop_status", arguments: ["job_id": .string(id.uuidString)]),
                               from: connection, stage: .three)
    }

    private func jobID(_ result: AgentToolResult) throws -> UUID {
        try #require(result.code == nil)
        #expect(result.fields["state"] == .string("asked"))
        let text = try agentTestString(result.fields["job_id"])
        return try #require(UUID(uuidString: text))
    }
}

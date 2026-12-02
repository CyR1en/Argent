import ArgentAgent
@testable import ArgentApp
import ArgentCore
import ArgentRoll
import ArgentTestSupport
import Foundation
import Testing

@MainActor
struct AgentStatusTests {
    @Test func returnsOnlyStatusFieldsFromTheCurrentOpeningAndConnection() async throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let model = agentFixtureModel(fixture)
        let name = "fixture\n\"" + String(repeating: "n", count: 300)
        try #require(model.bookmarks.addRoll(fixture.roll, name: name, origin: .inPlace) != nil)
        await model.open(fixture.roll)
        model.showFrame()
        let frame = try #require(model.shownFrame)
        let verified = try SourceDigests.read(frame.url)
        model.manualReadySources[frame.url] = verified
        model.manualEdits[frame.url] = try agentTestEdit(verified.sha256, exposure: 1.25)
        model.beginManualGesture(for: frame)
        model.manualEdits[frame.url] = try agentTestEdit(verified.sha256, exposure: 2)

        let container = try agentTestContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let service = AgentService(container: container)
        service.start(for: model)
        #expect(service.state.openingID == nil)
        try service.setEnabled(true)
        let connection = service.state.connect(hostName: nil)
        let other = service.state.connect(hostName: nil)
        let call = AgentCall(tool: "status")
        #expect(await service.dispatch(call, from: connection)?.code == .waitingForPerson)
        let opening = try #require(service.state.openingID)
        #expect(service.allow(connection, opening: opening, changeEdits: true, seePreviews: false))
        let mine = AgentChange(id: UUID(), connectionID: connection, openingID: opening, title: "/private/secret", frames: [frame.url])
        service.state.changes = [
            mine, AgentChange(id: UUID(), connectionID: other, openingID: opening, title: "other", frames: [frame.url]),
        ]
        let first = AgentDevelopJob(id: UUID(), connectionID: connection, openingID: opening, total: 2)
        let last = AgentDevelopJob(id: UUID(), connectionID: connection, openingID: opening, total: 1, phase: .running)
        let unrelated = AgentDevelopJob(id: UUID(), connectionID: other, openingID: opening, total: 1)
        service.state.jobs[first.id] = first
        service.state.jobs[last.id] = last
        service.state.jobs[unrelated.id] = unrelated
        service.state.jobs[first.id]?.completed = 1

        let result = try #require(await service.dispatch(call, from: connection))
        #expect(result.code == nil)
        #expect(result.pictures.isEmpty)
        #expect(Set(result.fields.keys) == [
            "build", "roll", "open_frame", "selection", "filter", "permissions", "busy", "newest_step", "newest_job",
        ])
        let roll = try agentTestObject(result.fields["roll"])
        let label = try agentTestString(roll["name"])
        #expect(label == "fixture \"" + String(repeating: "n", count: AgentCatalogue.resultLabelMaximum - 9))
        #expect(Set(roll.keys) == ["opening_id", "name", "frame_count", "look"])
        #expect(roll["opening_id"] == .string(opening.uuidString))
        #expect(roll["frame_count"] == .integer(8))
        let look = try agentTestObject(roll["look"])
        #expect(look["stock_id"] == .string("toy"))
        #expect(look["stock_name"] == .string("Toy"))
        let open = try agentTestObject(result.fields["open_frame"])
        let reference = try AgentFrameReference(#require(open["reference"]))
        #expect(reference.openingID == opening)
        #expect(reference.revision != nil)
        #expect(open["can_adjust"] == .bool(false))
        #expect(try agentTestObject(open["light"])["exposure"] == .number(1.25))
        #expect(try agentTestObject(open["presence"])["texture"] == .number(-3))
        #expect(result.fields["permissions"] == .object(["change_edits": .bool(true), "see_previews": .bool(false)]))
        #expect(result.fields["newest_step"] == .string(mine.id.uuidString))
        #expect(try agentTestObject(result.fields["newest_job"])["id"] == .string(last.id.uuidString))
        let wire = String(decoding: try JSONEncoder().encode(result.fields), as: UTF8.self)
        for forbidden in [fixture.root.path, "2026:10:21", "/private/secret", other.uuidString, unrelated.id.uuidString] {
            #expect(!wire.contains(forbidden))
        }
        await service.stop()
    }

    @Test func projectsNestedFieldsAndFixedErrorContext() throws {
        let descriptor = try #require(AgentCatalogue.all.first { $0.name == "status" })
        let refused = AgentToolResult(fields: ["path": .string("/outside/private"), "busy": .string("opening"),
                                                "field": .string("GPS"), "reference": .string("serial")],
                                      code: .appBusy, pictures: [Data([0xFF])])
        let output = AgentResultBuilder.build(refused, for: descriptor, stage: .one)
        #expect(output.fields["busy"] == .string("opening"))
        #expect(output.fields["next"] != nil)
        #expect(output.fields.keys.count == 2)
        #expect(output.code == .appBusy)
        #expect(output.pictures.isEmpty)
        let nested = ToolDescriptor("look", stage: .one, description: "", readOnly: true, outputSchema: .object([
            "items": ToolField(ToolSchema(["type": .string("array")], subschemas: ["items": .object([
                "name": ToolField(AgentCatalogue.resultLabelSchema, stage: .one, required: true),
                "later": ToolField(AgentCatalogue.resultLabelSchema, stage: .two),
            ])]), stage: .one, required: true),
        ]))
        let raw: AgentObject = ["items": .array([.object(["name": .string("roll\nname"), "path": .string("/outside/private"),
                                                         "later": .string("stage two")])]), "capture_time": .integer(123)]
        let projected = AgentResultBuilder.build(AgentToolResult(fields: raw), for: nested, stage: .one)
        #expect(projected.fields == ["items": .array([.object(["name": .string("roll name")])])])
    }
}

@MainActor
func agentFixtureModel(_ fixture: AgentFixtureRoll) -> RollModel {
    RollModel(bookmarks: BookmarkStore(file: fixture.bookmarks, securityScoped: false), stocksDirectory: fixture.stocks,
              userStocksDirectory: fixture.userStocks, decisions: AutoDecisionStore(library: fixture.library),
              flagStore: FlagStore(library: fixture.library), recipeLibrary: fixture.library, previewCache: fixture.previews,
              digestsFile: nil, presetStore: PresetStore(folder: fixture.presets))
}

func agentTestEdit(_ sha256: String, exposure: Float) throws -> ManualEdit {
    let baseline = AutomaticBaseline(sourceSHA256: sha256, stockID: "toy", stockDigest: "test",
                                     controls: RollControls(), aim: PrintAim(), analysisVersion: "test",
                                     baseRender: Recipe.Render(settings: DevelopSettings(), grain: .off))
    let adjustments = try ManualAdjustments(exposureEV: exposure, presence: Presence([.texture: -3]))
    return ManualEdit(adjustments: adjustments, baseline: baseline)
}

func agentTestObject(_ value: AgentValue?) throws -> AgentObject {
    if case .object(let fields) = value { return fields }
    throw AgentCode.invalidArguments
}

func agentTestString(_ value: AgentValue?) throws -> String {
    if case .string(let string) = value { return string }
    throw AgentCode.invalidArguments
}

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

        let result = try #require(await service.dispatch(call, from: connection, stage: .one))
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
        #expect(open["edited_parts"] == .array([.string("light"), .string("presence")]))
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

    @Test func statusKeepsImportedAndLoadedStockIDsWhole() async throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let archive = fixture.root.appendingPathComponent("Archive")
        try FileManager.default.copyItem(at: fixture.stocks.appendingPathComponent("toy"), to: archive)
        let manifest = archive.appendingPathComponent(Stock.manifestName)
        let original = try JSONSerialization.jsonObject(with: Data(contentsOf: manifest))
        var contents = try #require(original as? [String: Any])
        let prefix = "user-" + String(repeating: "a", count: 115)
        let importIDs = [prefix + "-first", prefix + "-second", "user-Az09_-",
                         "user-" + String(repeating: "b", count: 235)]
        let store = UserStockStore(folder: fixture.userStocks)
        for id in importIDs {
            contents["id"] = id
            try JSONSerialization.data(withJSONObject: contents).write(to: manifest)
            let imported = try store.importStock(from: archive)
            #expect(imported.id == id)
        }
        let dottedID = "user-Az09_-.v2"
        contents["id"] = dottedID
        try JSONSerialization.data(withJSONObject: contents).write(to: manifest)
        let imported = try store.importStock(from: archive)
        let replacementID = UserStockStore.makeID(from: imported.displayName, existingIDs: Set(importIDs))
        #expect(imported.id == replacementID)
        let loadedIDs = [dottedID, "user-" + String(repeating: "é", count: 250)]
        for (index, id) in loadedIDs.enumerated() {
            let folder = fixture.userStocks.appendingPathComponent("legacy-\(index)")
            try FileManager.default.copyItem(at: archive, to: folder)
            contents["id"] = id
            try JSONSerialization.data(withJSONObject: contents)
                .write(to: folder.appendingPathComponent(Stock.manifestName))
        }

        let model = agentFixtureModel(fixture)
        await model.open(fixture.roll)
        let container = try agentTestContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let service = AgentService(container: container)
        service.start(for: model)
        try service.setEnabled(true)
        let connection = service.state.connect(hostName: nil)
        let call = AgentCall(tool: "status")
        #expect(await service.dispatch(call, from: connection)?.code == .waitingForPerson)
        let opening = try #require(service.state.openingID)
        #expect(service.allow(connection, opening: opening, changeEdits: false, seePreviews: false))

        for id in importIDs + [replacementID] + loadedIDs {
            let index = try #require(model.installedStocks.firstIndex { $0.id == id })
            model.selectStock(index)
            let result = try #require(await service.dispatch(call, from: connection))
            #expect(result.code == nil, "Status rejected stock ID \(id)")
            if result.code == nil {
                let roll = try agentTestObject(result.fields["roll"])
                let look = try agentTestObject(roll["look"])
                #expect(look["stock_id"] == .string(id))
                #expect(look["rendered_stock_id"] == .string(id))
            }
        }

        try await model.flushManualSaves()
        let frame = try #require(model.selectedFrame)
        let stock = try #require(model.currentStock)
        let missingID = "user-retired.v2"
        let source = try SourceDigests.read(frame.url)
        var recipe = Recipe(frame: frame, byteCount: Int(source.source.size), stock: stock, stockDigest: stock.digest,
                            roll: model.controls, own: FrameControls(), editRevision: model.editRevision + 1)
        recipe.stock.id = missingID
        recipe.raw.sha256 = source.sha256
        try recipe.encoded().write(to: RecipeStore.besideRaw(frame.url))
        await model.open(fixture.roll)
        await model.manualRestoreTask?.value
        let restoredConnection = service.state.connect(hostName: nil)
        _ = await service.dispatch(call, from: restoredConnection)
        let restoredOpening = try #require(service.state.openingID)
        try #require(service.allow(restoredConnection, opening: restoredOpening, changeEdits: false, seePreviews: false))
        let restoredStatus = try #require(await service.dispatch(call, from: restoredConnection))
        #expect(restoredStatus.code == nil)
        if restoredStatus.code == nil {
            let roll = try agentTestObject(restoredStatus.fields["roll"])
            let look = try agentTestObject(roll["look"])
            let renderedID = model.currentStock.map { AgentValue.string($0.id) } ?? .null
            #expect(look["stock_id"] == .string(missingID))
            #expect(look["rendered_stock_id"] == renderedID)
        }
        await service.stop()
    }

    @Test func replacingAnImportedStockInvalidatesRollAndFrameRevisions() async throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let archive = fixture.root.appendingPathComponent("Replacement")
        try FileManager.default.copyItem(at: fixture.stocks.appendingPathComponent("toy"), to: archive)
        let manifest = archive.appendingPathComponent(Stock.manifestName)
        var document = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
        document["id"] = "user-replacement"
        try JSONSerialization.data(withJSONObject: document).write(to: manifest)
        let store = UserStockStore(folder: fixture.userStocks)
        let first = try store.importStock(from: archive)

        let model = agentFixtureModel(fixture)
        await model.open(fixture.roll)
        model.selectStock(try #require(model.installedStocks.firstIndex { $0.id == first.id }))
        model.showFrame()
        let frame = try #require(model.shownFrame)
        model.manualReadySources[frame.url] = try SourceDigests.read(frame.url)
        let container = try agentTestContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let service = AgentService(container: container)
        service.start(for: model)
        try service.setEnabled(true)
        let connection = service.state.connect(hostName: nil)
        let call = AgentCall(tool: "status")
        #expect(await service.dispatch(call, from: connection)?.code == .waitingForPerson)
        let opening = try #require(service.state.openingID)
        #expect(service.allow(connection, opening: opening, changeEdits: true, seePreviews: false))

        func readLook() async throws -> (String, AgentFrameReference) {
            let result = try #require(await service.dispatch(call, from: connection))
            #expect(result.code == nil)
            let roll = try agentTestObject(result.fields["roll"])
            let look = try agentTestObject(roll["look"])
            let open = try agentTestObject(result.fields["open_frame"])
            return try (agentTestString(look["revision"]), AgentFrameReference(#require(open["reference"])))
        }

        let (oldLook, oldFrame) = try await readLook()
        model.deleteCustomStock(first)
        #expect(model.missingRollStockID == first.id)
        var negative = try #require(document["negative"] as? [String: Any])
        var encoding = try #require(negative["logEncoding"] as? [String: Any])
        encoding["midGray"] = 0.22
        negative["logEncoding"] = encoding
        document["negative"] = negative
        try JSONSerialization.data(withJSONObject: document).write(to: manifest)
        let replacement = try store.importStock(from: archive)
        #expect(replacement.id == first.id)
        #expect(replacement.digest == first.digest)
        #expect(replacement.negative.encoding.midGray != first.negative.encoding.midGray)
        model.reloadUserStocks()

        let (newLook, newFrame) = try await readLook()
        #expect(newFrame.openingID == opening)
        #expect(newFrame.frameID == oldFrame.frameID)
        #expect(newLook != oldLook)
        #expect(try #require(newFrame.revision) != #require(oldFrame.revision))
        #expect(throws: AgentCode.editChanged) { try service.state.references.resolve(oldFrame, in: model, forWrite: true) }
        #expect(try service.state.references.resolve(newFrame, in: model, forWrite: true).url == frame.url)
        await service.stop()
    }

    @Test func rejectsAResultOutsideItsNumericBounds() {
        let bounded = ToolSchema(["type": .string("integer"), "minimum": .integer(0), "maximum": .integer(200)])
        let tool = ToolDescriptor("look", stage: .one, description: "", readOnly: true, outputSchema: .object([
            "halation": ToolField(bounded, stage: .one, required: true),
        ]))
        let valid = AgentToolResult(fields: ["halation": .integer(200)])
        let invalid = AgentToolResult(fields: ["halation": .integer(201)], pictures: [Data([0xFF])])
        #expect(AgentResultBuilder.build(valid, for: tool, stage: .one).fields == valid.fields)
        let refused = AgentResultBuilder.build(invalid, for: tool, stage: .one)
        #expect(refused.code?.rawValue == "internal_error")
        #expect(Set(refused.fields.keys) == ["next"])
        #expect(refused.pictures.isEmpty)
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

/// The bytes of a reply's text, as the bridge writes it.
func agentTestTextBytes(_ fields: AgentObject) throws -> Int {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(fields).count
}

/// Without the revisions of the frame references in it. A read gives a frame its revision once the raw has gone two seconds without a
/// change, and a fixture's new raws may get there between two reads.
func withoutRevisions(_ value: AgentValue) -> AgentValue {
    switch value {
    case .object(let fields):
        .object(fields.filter { $0.key != "revision" || fields["frame_id"] == nil }.mapValues(withoutRevisions))
    case .array(let items): .array(items.map(withoutRevisions))
    default: value
    }
}

func withoutRevisions(_ rows: [AgentObject]) -> [AgentObject] { rows.map { $0.mapValues(withoutRevisions) } }

func agentTestString(_ value: AgentValue?) throws -> String {
    if case .string(let string) = value { return string }
    throw AgentCode.invalidArguments
}

import ArgentAgent
@testable import ArgentApp
import ArgentCore
import ArgentRoll
import ArgentTestSupport
import Foundation
import Testing

@MainActor
struct AgentReferencesTests {
    @Test func repeatedNamesGetDistinctHandlesAndReopeningInvalidatesBoth() async throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let model = agentFixtureModel(fixture)
        let references = AgentReferences()
        await model.open(fixture.duplicateNamesRoll)
        let frames = try #require(model.roll?.frames)
        try #require(frames.count == 2)
        #expect(frames[0].name == frames[1].name)
        let one = try #require(references.reference(for: frames[0], in: model))
        let two = try #require(references.reference(for: frames[1], in: model))
        #expect(one.frameID != two.frameID)
        #expect(one.openingID == two.openingID)
        #expect(try references.resolve(one, in: model).url == frames[0].url)
        #expect(try references.resolve(two, in: model).url == frames[1].url)
        let unknown = AgentFrameReference(openingID: one.openingID, frameID: UUID())
        #expect(throws: AgentCode.unknownReference) { try references.resolve(unknown, in: model) }

        await model.open(fixture.duplicateNamesRoll)
        let reopened = try #require(references.reference(for: frames[0], in: model))
        #expect(reopened.openingID != one.openingID)
        #expect(reopened.frameID != one.frameID)
        #expect(throws: AgentCode.rollChanged) { try references.resolve(one, in: model) }
        model.dropFrames([frames[1].url])
        #expect(references.synchronize(with: model) != reopened.openingID)
        #expect(throws: AgentCode.rollChanged) { try references.resolve(reopened, in: model) }
    }

    @Test func liveRevisionIncludesRawEditOwnLookAndInheritedControls() async throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let model = agentFixtureModel(fixture)
        await model.open(fixture.roll)
        let frame = try #require(model.roll?.frames.first)
        let verified = try SourceDigests.read(frame.url)
        model.manualReadySources[frame.url] = verified
        let references = AgentReferences()
        let original = try #require(references.reference(for: frame, in: model))
        let revision = try #require(original.revision)
        #expect(AgentFrameReference.isRevision(revision))
        #expect(try AgentFrameReference(original.value) == original)
        #expect(try references.resolve(original, in: model, forWrite: true).url == frame.url)
        var readOnly = original
        readOnly.revision = nil
        #expect(try references.resolve(readOnly, in: model).url == frame.url)
        #expect(throws: AgentCode.invalidArguments) { try references.resolve(readOnly, in: model, forWrite: true) }

        model.manualEdits[frame.url] = try agentTestEdit(verified.sha256, exposure: 1)
        let edited = try #require(references.revision(of: frame, in: model))
        #expect(edited != revision)
        #expect(throws: AgentCode.editChanged) { try references.resolve(original, in: model, forWrite: true) }
        model.overrides[frame.url] = FrameControls(labBalance: .auto)
        let own = try #require(references.revision(of: frame, in: model))
        #expect(own != edited)
        model.controls.labBalance = .cool
        let afterRollBalance = try #require(references.revision(of: frame, in: model))
        #expect(afterRollBalance != own)
        model.controls.ratedAt = .oneStopOver
        let inherited = try #require(references.revision(of: frame, in: model))
        #expect(inherited != afterRollBalance)
        var bytes = try Data(contentsOf: frame.url)
        bytes.append(0x41)
        try bytes.write(to: frame.url, options: .atomic)
        model.manualReadySources[frame.url] = try SourceDigests.read(frame.url)
        #expect(references.revision(of: frame, in: model) != inherited)

        let outside = fixture.root.appendingPathComponent("outside.ARW")
        try bytes.write(to: outside)
        try FileManager.default.removeItem(at: frame.url)
        try FileManager.default.createSymbolicLink(at: frame.url, withDestinationURL: outside)
        #expect(references.revision(of: frame, in: model) == nil)
        #expect(throws: AgentCode.sourceUnavailable) { try references.resolve(readOnly, in: model) }
    }

    @Test func aSymlinkToTheRollKeepsItsFramesReachable() async throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let alias = fixture.root.appendingPathComponent("Fixture Roll Alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.roll)
        let model = agentFixtureModel(fixture)
        await model.open(alias)
        let frame = try #require(model.roll?.frames.first)
        let references = AgentReferences()
        let handle = try #require(references.reference(for: frame, in: model))
        #expect(try references.resolve(handle, in: model).url == frame.url)
    }

    @Test func aFrameRevisionStaysLocalAndDoesNotReturnAfterAnObservedChange() async throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let model = agentFixtureModel(fixture)
        await model.open(fixture.roll)
        let frames = try #require(model.roll?.frames)
        let frame = try #require(frames.first)
        let other = try #require(frames.dropFirst().first)
        let verified = try SourceDigests.read(frame.url)
        model.manualReadySources[frame.url] = verified
        model.manualReadySources[other.url] = try SourceDigests.read(other.url)

        let references = AgentReferences()
        let first = try #require(references.revision(of: frame, in: model))
        let untouched = try #require(references.revision(of: other, in: model))
        model.manualEdits[frame.url] = try agentTestEdit(verified.sha256, exposure: 1)
        let edited = try #require(references.revision(of: frame, in: model))
        #expect(edited != first)
        model.manualEdits[frame.url] = nil
        let restored = try #require(references.revision(of: frame, in: model))
        #expect(restored != first && restored != edited)
        #expect(references.revision(of: frame, in: model) == restored)
        #expect(references.revision(of: other, in: model) == untouched)
    }

    @Test func stockAndPresetRevisionsFollowTheirContents() throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let folder = fixture.stocks.appendingPathComponent("toy")
        let stock = try Stock.load(from: folder)
        let first = try #require(AgentReferences.stockRevision(stock))
        #expect(AgentReferences.stockRevision(stock, renderDigest: stock.digest) == first)
        let manifest = folder.appendingPathComponent(Stock.manifestName)
        var document = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
        document["displayName"] = "Same stock, new label"
        try JSONSerialization.data(withJSONObject: document).write(to: manifest)
        let renamed = try Stock.load(from: folder)
        #expect(renamed.id == stock.id)
        #expect(AgentReferences.stockRevision(renamed) != first)
        #expect(AgentReferences.stockRevision(stock, renderDigest: "another render") != first)

        var negative = try #require(document["negative"] as? [String: Any])
        var encoding = try #require(negative["logEncoding"] as? [String: Any])
        encoding["midGray"] = 0.22
        negative["logEncoding"] = encoding
        document["negative"] = negative
        try JSONSerialization.data(withJSONObject: document).write(to: manifest)
        let reencoded = try Stock.load(from: folder)
        #expect(reencoded.negative.encoding.midGray != renamed.negative.encoding.midGray)
        #expect(AgentReferences.stockRevision(reencoded, renderDigest: renamed.digest)
                != AgentReferences.stockRevision(renamed, renderDigest: renamed.digest))

        var preset = UserPreset(name: "fixture", baseStockID: stock.id)
        let initial = try #require(AgentReferences.presetRevision(preset))
        let id = preset.id
        preset.halation = 25
        #expect(preset.id == id)
        #expect(AgentReferences.presetRevision(preset) != initial)
    }
}

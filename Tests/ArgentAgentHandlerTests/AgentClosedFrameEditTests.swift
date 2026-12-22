import ArgentAgent
@testable import ArgentApp
import ArgentCore
@testable import ArgentRoll
import Foundation
import Testing

/// A single `reference` for a frame that is not the open one.
@MainActor @Suite(.serialized)
struct AgentClosedFrameEditTests {
    private static let patch: AgentObject = [
        "light": .object(["exposure": .number(0.6), "contrast": .integer(12)]),
        "presence": .object(["clarity": .integer(9)]),
        "balance": .object(["warmth": .integer(-6)]),
        "geometry": .object(["crop_to": .object(["aspect": .string("3:4"), "center": .object(["x": .number(0.3), "y": .number(0.5)])])]),
    ]

    @Test(arguments: [false, true])
    func theEditEqualsTheOpenFramesAndTheOneMadeByHand(besideAnOpenFrame: Bool) async throws {
        let closed = try await BatchEditFixture.open(), open = try await BatchEditFixture.open(), hand = try await BatchEditFixture.open()
        defer { closed.remove(); open.remove(); hand.remove() }
        let model = closed.model, frame = closed.frames[3]
        if besideAnOpenFrame { try await closed.openInspector(on: closed.frames[0]) }
        let shown = model.shownFrame, selected = model.selected, page = model.workspacePage
        #expect(shown != frame && (shown != nil) == besideAnOpenFrame)

        let reply = try await closed.adjustOne(frame, Self.patch)
        #expect(reply["outcome"] == .string("applied") && reply["save"] == .string("saved") && reply["published"] == .bool(true))
        #expect(reply["reference"] == (try closed.reference(frame)).value)
        #expect(closed.state.changes.map(\.frames) == [[frame.url]])
        #expect(reply["step_id"] == closed.state.changes.first.map { .string($0.id.uuidString) })

        try await open.openInspector(on: open.frames[3])
        var asOpen = try await open.adjustOne(open.frames[3], Self.patch), asClosed = reply
        #expect(closed.manager.undoActionName == open.manager.undoActionName)
        for key in ["reference", "step_id"] { asOpen[key] = nil; asClosed[key] = nil }
        #expect(asClosed == asOpen)

        let inspected = hand.frames[3]
        try await hand.openInspector(on: inspected)
        let (width, height) = AgentGeometryCodec.validationSourceDimensions(for: inspected)
        hand.model.setGeometry(try hand.model.geometrySettings(for: inspected).settingAspectLock(.threeByFour)
            .settingLargestCrop(around: MaskPoint(x: 0.3, y: 0.5), sourceWidth: width, sourceHeight: height), for: inspected)
        let sliders: [(ManualAdjustments.Slider, Float)] = [(.light(.exposure), 0.6), (.light(.contrast), 12), (.presence(.clarity), 9),
                                                            (.balance(.warmth), -6)]
        for (slider, value) in sliders { hand.model.moveLight(slider, to: value, for: inspected) }
        try await hand.model.flushManualSaves()
        let made = try #require(model.manualEdits[frame.url])
        #expect(made == open.model.manualEdits[open.frames[3].url] && made == hand.model.manualEdits[inspected.url])

        closed.manager.undo()
        #expect(!closed.manager.canUndo && model.manualEdits[frame.url] == nil)
        closed.manager.redo()
        #expect(model.manualEdits[frame.url] == made)
        #expect(model.shownFrame == shown && model.selected == selected && model.workspacePage == page)
        try await model.flushManualSaves()

        let again = try await closed.adjustOne(frame, Self.patch)
        #expect(again["outcome"] == .string("unchanged") && again["step_id"] == nil && again["save"] == nil)
        #expect(again["light"] == reply["light"] && closed.state.changes.count == 1)
    }

    @Test func aRefusalIsTheCallsOwnAndNamesTheFrame() async throws {
        let fixture = try await BatchEditFixture.openWithDamagedRecipe()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frames[2]
        let damaged = try #require(fixture.frames.first { $0.url.lastPathComponent == "DSC00001.ARW" })
        try #require(frame != damaged)
        let light: AgentObject = ["light": .object(["exposure": .number(0.5)])]
        func refusal(_ reference: AgentFrameReference, _ patch: AgentObject) async throws -> AgentToolResult {
            let refused = try await fixture.refusal(fixture.adjust(patch.merging(["reference": reference.value]) { _, new in new }))
            #expect(refused.fields["reference"] == reference.value && refused.fields["outcome"] == nil)
            return refused
        }

        let unreadable = try await refusal(fixture.reference(damaged), light)
        #expect(unreadable.code == .notReady && unreadable.fields["reason"] == .string("saved_adjustments_unreadable"))

        var stale = try fixture.reference(frame)
        stale.revision = String(repeating: "0", count: 64)
        #expect(try await refusal(stale, light).code == .editChanged)

        model.beginManualGesture(for: frame)
        #expect(try await refusal(fixture.reference(frame), light).code == .frameBusy)
        model.cancelManualGesture(for: frame)

        let gray = try #require(MonochromeFilm.stocks.first)
        installAgentTestStocks([gray], in: model)
        model.setRestoredFrameControls(FrameControls(stock: gray.id), url: frame.url)
        let balance = try await refusal(fixture.reference(frame), ["balance": .object(["magenta": .integer(4)])])
        #expect(balance.code == .invalidArguments && balance.fields["field"] == .string("arguments.balance"))
        #expect(balance.fields["next"] == .string(AgentResultBuilder.RefusalAdvice.balanceOnMonochrome.rawValue))

        #expect(fixture.state.changes.isEmpty && !fixture.manager.canUndo && model.manualEdits.isEmpty)
    }

    @Test func leavingTheOpenFrameWhileItPreparesStillEditsIt() async throws {
        let fixture = try await OpenFrameEditFixture.open(visible: false)
        defer { fixture.remove() }
        let waiting = try await waitingCall(fixture, stage: .two)
        fixture.model.showRoll()
        let result = try await waiting.task.value
        #expect(result.fields["outcome"] == .string("applied") && result.fields["save"] == .string("saved"))
        #expect(fixture.model.manualAdjustments(for: fixture.frame).exposureEV == 1)
        #expect(fixture.model.shownFrame == nil && fixture.state.changes.count == 1)
        fixture.manager.undo()
        #expect(!fixture.manager.canUndo && fixture.model.manualEdits[fixture.frame.url] == nil)
        try await fixture.model.flushManualSaves()
    }
}

private extension BatchEditFixture {
    /// The fields an agent reads for an edit of one frame, having passed the tool's output schema.
    func adjustOne(_ frame: Frame, _ patch: AgentObject) async throws -> AgentObject {
        let result = try await adjust(patch.merging(["reference": reference(frame).value]) { _, new in new })
        let descriptor = try #require(AgentCatalogue.tools(at: .two).first { $0.name == "adjust_frames" })
        let projected = AgentResultBuilder.build(result, for: descriptor, stage: .two)
        try #require(projected.code == nil, "\(projected.fields)")
        return projected.fields
    }
}

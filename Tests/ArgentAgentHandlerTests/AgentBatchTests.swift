import AppKit
import ArgentAgent
@testable import ArgentApp
import ArgentCore
import ArgentRoll
import ArgentTestSupport
import Foundation
import SwiftUI
import Testing

@MainActor @Suite(.serialized)
struct AgentBatchTests {
    @Test func damagedSavedAdjustmentsAreNamedInBatchAndOpenFrameRefusals() async throws {
        let marker = "fixture malformed saved adjustments"
        let bytes = Data("{ \(marker)".utf8)
        let fixture = try await BatchEditFixture.openWithDamagedRecipe(bytes)
        defer { fixture.remove() }
        let model = fixture.model
        let frame = try #require(fixture.frames.first { $0.url.lastPathComponent == "DSC00001.ARW" })
        let reference = try fixture.reference(frame)
        #expect(model.adjustmentIssue(for: frame) != nil)
        #expect(model.manualPreparationErrors[frame.url] == nil)
        #expect(!model.hasManualAdjustments(frame) && !model.manualIssueRequiresReapply(for: frame))
        #expect(!model.canAdjust(frame))

        let light: AgentValue = .object(["exposure": .number(0.25)])
        let batch = try await fixture.adjust([reference], ["light": light])
        let row = try #require(fixture.outcomes(batch).first)
        #expect(row["outcome"] == .string("skipped"))
        #expect(row["code"] == .string("not_ready"))

        model.selection = frame.id
        model.showFrame()
        try #require(model.shownFrame == frame)
        let context = try AgentToolContext(model: model, state: fixture.state, connectionID: fixture.connection,
            openingID: #require(fixture.state.references.synchronize(with: model)), stage: .one,
            deadline: .now + .seconds(4), checkAccess: { _ in }, reportProgress: { _, _ in })
        let call = AgentCall(tool: "adjust_frames", arguments: ["reference": reference.value, "light": light])
        let raw = try await AgentToolHandler.adjustFrames.run(call, context)
        let descriptor = try #require(AgentCatalogue.tools(at: .one).first { $0.name == call.tool })
        let reply = AgentResultBuilder.build(raw, for: descriptor, stage: .one)
        #expect(reply.code == .notReady)

        for fields in [row, reply.fields] {
            #expect(fields["reference"] == reference.value)
            #expect(fields["reason"] == .string("saved_adjustments_unreadable"))
            #expect(fields["next"] == .string("This frame’s saved adjustments could not be read. An agent cannot repair them. Leave this frame out and tell the person which frame it is."))
            #expect(!String(describing: fields).contains(marker))
        }
        #expect(fixture.state.changes.isEmpty)
        #expect(try Data(contentsOf: RecipeStore.besideRaw(frame.url)) == bytes)
    }

    @Test func clearedNativeIssueDoesNotReuseUnreadableEvidence() async throws {
        let fixture = try await BatchEditFixture.openWithDamagedRecipe()
        defer { fixture.remove() }
        let model = fixture.model
        let frame = try #require(fixture.frames.first { $0.url.lastPathComponent == "DSC00001.ARW" })
        try #require(model.agentAdjustmentRefusal(for: frame).fields["reason"] == .string("saved_adjustments_unreadable"))
        _ = model.putBack(.init(edit: nil, held: nil, issue: nil), for: frame)
        #expect(model.adjustmentIssue(for: frame) == nil)
        #expect(model.agentAdjustmentRefusal(for: frame).fields["reason"] == .string("adjustment_unavailable"))
    }

    @Test func overwrittenNativeIssueDoesNotReuseUnreadableEvidence() async throws {
        let fixture = try await BatchEditFixture.openWithDamagedRecipe()
        defer { fixture.remove() }
        let model = fixture.model
        let frame = try #require(fixture.frames.first { $0.url.lastPathComponent == "DSC00001.ARW" })
        try #require(model.agentAdjustmentRefusal(for: frame).fields["reason"] == .string("saved_adjustments_unreadable"))
        let digest = try SourceDigests.shared.digest(of: frame.url).sha256
        model.manualEdits[frame.url] = try agentTestEdit(digest, exposure: 0.25)
        model.holdManualForChangedSource(frame.url)
        #expect(model.manualIssueRequiresReapply(for: frame))
        #expect(model.agentAdjustmentRefusal(for: frame).fields["reason"] == .string("adjustments_held"))
        model.heldManualEdits[frame.url] = nil
        #expect(model.agentAdjustmentRefusal(for: frame).fields["reason"] == .string("adjustment_unavailable"))
    }

    @Test func adjustmentRefusalsNameOnlyTheRecoveryTheAppOffers() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frames[0], url = frame.url
        try await fixture.openInspector(on: frame)
        let values = try ManualAdjustments(exposureEV: 0.25, highlights: 10)
        let edit = try #require(model.agentFrameEdit(for: frame, values: values, own: model.frameControls(frame)).edit)
        let unknown = "Argent could not use this frame’s adjustments. Leave the frame out and tell the person which frame it is."
        let update = "Ask the person to follow the warning in Light or Masks for this frame, then read this frame again."
        let reapply = "Argent is holding this frame’s saved adjustments aside. Ask the person to review Reapply Adjustments in the Adjust inspector. Read the frame again if they reapply them."
        let retry = "Ask the person to use Retry in this frame’s Adjust inspector. Read the frame again if preparation succeeds."
        let stale = "Ask the person to update this frame's Automatic baseline in Argent, then read this frame again."
        let mask = Mask(components: [MaskComponent(shape: .linear(
            .init(full: .init(x: 0, y: 0), zero: .init(x: 1, y: 1))))])
        let masks = try MaskSet(masks: [mask])

        enum Action { case none, retry, reapply, update, masksUpdate }
        typealias Case = (name: String, reason: String?, next: String, action: Action,
                          change: (inout ManualEdit?) -> Void)
        let cases: [Case] = [
            ("no edit", "adjustment_unavailable", unknown, .none, { $0 = nil }),
            ("RAW could not be verified", nil, retry, .retry, { _ in model.manualPreparationErrors[url] = "RAW digest failed" }),
            ("read could be retried", nil, retry, .retry, { _ in model.manualPreparationErrors[url] = "read failed" }),
            ("RAW replaced while open", "adjustments_held", reapply, .reapply, { value in
                model.heldManualEdits[url] = value
                model.manualErrors[url] = "RAW changed in this opening"
                value = nil
            }),
            ("recipe belongs to an earlier RAW", "adjustments_held", reapply, .reapply, { value in
                model.heldManualEdits[url] = value
                model.manualErrors[url] = "recipe belongs to an earlier RAW"
                value = nil
            }),
            ("native Reapply failed and edit stays held", "adjustments_held", reapply, .reapply, { value in
                model.heldManualEdits[url] = value
                model.manualErrors[url] = "conversion failed"
                value = nil
            }),
            ("native baseline rebuild threw an unknown error", "adjustment_unavailable", unknown, .update, { _ in
                model.manualErrors[url] = "baseline rebuild failed"
            }),
            ("history restored an unknown issue", "adjustment_unavailable", unknown, .none, { value in
                model.manualErrors[url] = "restored issue"
                value = nil
            }),
            ("stock changed, but another issue stands", "adjustment_unavailable", unknown, .update, { value in
                model.manualErrors[url] = "unclassified issue"
                value?.baseline.stockDigest = "older-digest"
            }),
            ("stock changed", "baseline_outdated", stale, .update, { $0?.baseline.stockDigest = "older-digest" }),
            ("resolver unavailable", "baseline_update_needed", update, .update, {
                $0?.baseline.resolverVersion = "fixture-resolver"
                $0?.baseline.controls.ratedAt = .oneStopOver
            }),
            ("invalid baseline", "baseline_update_needed", update, .update, { $0?.baseline.baseRender.labBalance = [] }),
            ("invalid Light reference", "baseline_update_needed", update, .update, { $0?.baseline.aim.level = 33 }),
            ("unsupported Light compiler", "baseline_update_needed", update, .update, { $0?.curveVersion = "fixture-compiler" }),
            ("older Light cannot add first mask", "baseline_update_needed", update, .masksUpdate, {
                $0?.curveVersion = ManualRenderSettings.exposedBaseVersion
            }),
            ("older Light cannot render saved masks", "baseline_update_needed", update, .update, {
                $0?.curveVersion = ManualRenderSettings.exposedBaseVersion
                $0?.adjustments = values.settingMasks(masks)
            }),
            ("only a rendered mask digest remains", "adjustment_unavailable", unknown, .update, {
                $0?.adjustments = values.settingMasks(masks.digestOnly)
            }),
            ("empty edit cannot be updated", "adjustment_unavailable", unknown, .update, {
                $0?.adjustments = .identity
                $0?.baseline.baseRender.labBalance = []
            }),
        ]
        let noRecovery = [
            "changed RAW without saved manual values", "conflicting working recipe", "unsafe edit lineage",
            "unverified identity while persisting", "undecodable binding", "recipe encoding failed", "unclassified load failure",
        ]
        for row in cases + noRecovery.map({ name -> Case in
            (name, "adjustment_unavailable", unknown, .none, { value in
                model.manualErrors[url] = name
                value = nil
            })
        }) {
            model.manualErrors[url] = nil
            model.manualPreparationErrors[url] = nil
            model.heldManualEdits[url] = nil
            var candidate: ManualEdit? = edit
            row.change(&candidate)
            model.manualEdits[url] = candidate
            let reply = model.agentAdjustmentRefusal(for: frame)
            let action: Action
            if model.manualPreparationErrors[url] != nil { action = .retry }
            else if model.manualIssueRequiresReapply(for: frame) { action = .reapply }
            else if model.manualIssue(for: frame) != nil && model.hasManualAdjustments(frame) { action = .update }
            else if model.canAdjust(frame) && model.maskCompilerGate(for: frame) == .needsUpdate { action = .masksUpdate }
            else { action = .none }
            let name = Comment(rawValue: row.name)
            #expect(action == row.action, name)
            #expect(reply.code == (action == .retry ? .sourceUnavailable : .notReady), name)
            #expect(reply.fields["reason"] == row.reason.map(AgentValue.string), name)
            #expect(reply.fields["next"] == .string(row.next), name)
        }

        model.manualErrors[url] = nil
        model.manualEdits[url] = edit
        model.films?.reloadStocks([])
        #expect(model.stock(for: frame) == nil && model.adjustmentIssue(for: frame) == nil)
        let missingStock = model.agentAdjustmentRefusal(for: frame)
        #expect(missingStock.fields["reason"] == .string("adjustment_unavailable"))
        #expect(missingStock.fields["next"] == .string(unknown))

        for warning in [
            #"{"format":"another format","version":1}"#,
            """
            {"format":"\(Recipe.formatName)","version":\(Recipe.currentVersion + 1)}
            """,
        ] {
            let unreadable = try await BatchEditFixture.openWithDamagedRecipe(Data(warning.utf8))
            defer { unreadable.remove() }
            let frame = try #require(unreadable.frames.first { $0.url.lastPathComponent == "DSC00001.ARW" })
            let result = unreadable.model.agentAdjustmentRefusal(for: frame)
            #expect(result.code == .notReady)
            #expect(result.fields["reason"] == .string("saved_adjustments_unreadable"))
            #expect(result.fields["next"] == .string("This frame’s saved adjustments could not be read. An agent cannot repair them. Leave this frame out and tell the person which frame it is."))
            #expect(!unreadable.model.canAdjust(frame) && !unreadable.model.hasManualAdjustments(frame))
            #expect(!unreadable.model.manualIssueRequiresReapply(for: frame))
            #expect(unreadable.model.manualPreparationErrors[frame.url] == nil)
        }
    }

    @Test func fiveFramesShareOneUndoStep() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frames = Array(fixture.frames.prefix(5))
        let references = try frames.map(fixture.reference)
        let selection = fixture.model.selected
        let result = try await fixture.adjust(references, ["light_offset": .object(["exposure": .number(0.5)])])
        let outcomes = try fixture.outcomes(result)
        #expect(outcomes.count == frames.count)
        #expect(outcomes.allSatisfy { $0["outcome"] == .string("applied") && $0["save"] == .string("saved") && $0["published"] == .bool(true) })
        #expect(fixture.manager.undoActionName == "Agent: Exposure on 5 Frames")
        #expect(fixture.manager.groupsByEvent && fixture.manager.groupingLevel == 0)
        let change = try #require(fixture.state.changes.last)
        #expect(change.frames == frames.map(\.url))
        #expect(result.fields["step_id"] == .string(change.id.uuidString))
        for (frame, reference) in zip(frames, references) {
            #expect(change.revisions[frame.url]?.before == reference.revision)
            #expect(change.revisions[frame.url]?.after == (try fixture.reference(frame)).revision)
            #expect(fixture.model.manualAdjustments(for: frame).exposureEV == 0.5)
        }
        fixture.manager.undo()
        #expect(fixture.model.selected == selection)
        #expect(fixture.model.shownFrame == nil)
        #expect(!fixture.manager.canUndo)
        #expect(frames.allSatisfy { fixture.model.manualEdits[$0.url] == nil })
        fixture.manager.redo()
        #expect(frames.allSatisfy { fixture.model.manualAdjustments(for: $0).exposureEV == 0.5 })
        try await fixture.model.flushManualSaves()
    }

    @Test func aClosedFrameSentAsTheOpenOneIsPointedToReferences() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let reference = try fixture.reference(fixture.frames[0])
        let geometry: AgentObject = ["geometry": .object(["crop_to": .object(["aspect": .string("3:4"), "center": .object(["x": .number(0.4), "y": .number(0.5)])])])]
        let context = try AgentToolContext(model: fixture.model, state: fixture.state, connectionID: fixture.connection,
            openingID: #require(fixture.state.references.synchronize(with: fixture.model)), stage: .two, deadline: .now + .seconds(4),
            checkAccess: { _ in }, reportProgress: { _, _ in })
        let refused = try await AgentToolHandler.adjustFrames.run(
            AgentCall(tool: "adjust_frames", arguments: geometry.merging(["reference": reference.value]) { _, new in new }), context)
        #expect(refused.code == .noFrameOpen)
        let tool = try #require(AgentCatalogue.tools(at: .two).first { $0.name == "adjust_frames" })
        let advice = AgentResultBuilder.build(refused, for: tool, stage: .two).fields["next"]
        #expect(advice == .string("Send the frame in references. reference edits only the open frame."))
        let applied = try fixture.outcomes(await fixture.adjust([reference], geometry))
        #expect(applied.map { $0["outcome"] } == [.string("applied")])
        try await fixture.model.flushManualSaves()
    }

    @Test func heldFrameIsLeftOutAndItsSliderStaysHeld() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let held = fixture.frames[0]
        try await fixture.openInspector(on: held)
        let frames = Array(fixture.frames.prefix(5))
        let references = try frames.map(fixture.reference)
        fixture.model.beginLightAdjusting(for: held)
        let selection = fixture.model.selected
        let result = try await fixture.adjust(references, ["light_offset": .object(["exposure": .number(0.5)])])
        let outcomes = try fixture.outcomes(result)
        #expect(outcomes[0]["code"] == .string("frame_busy"))
        #expect(outcomes.dropFirst().allSatisfy { $0["outcome"] == .string("applied") })
        #expect(fixture.manager.undoActionName == "Agent: Exposure on 4 Frames")
        #expect(fixture.model.manualGestures[held.url] != nil && fixture.model.lightAdjusting == held.url)
        #expect(fixture.model.shownFrame == held && fixture.model.selected == selection)
        fixture.model.endLightAdjusting(for: held)
    }

    @Test func offScreenPinMatchesTheInspectorAfterReopen() async throws {
        let agent = try await BatchEditFixture.open()
        defer { agent.remove() }
        let hand = try await BatchEditFixture.open()
        defer { hand.remove() }
        let target = agent.frames[4], inspected = hand.frames[4]
        #expect(agent.model.shownFrame == nil && agent.model.visibleAutomatic[target.url] == nil)
        let result = try await agent.adjust([agent.reference(target)], ["light": .object(["exposure": .number(0.75)])])
        #expect(try agent.outcomes(result).first?["save"] == .string("saved"))
        try await hand.openInspector(on: inspected)
        hand.manager.beginUndoGrouping()
        hand.model.setManualAdjustments(try ManualAdjustments(exposureEV: 0.75), for: inspected)
        hand.manager.endUndoGrouping()
        try await hand.model.flushManualSaves()
        let agentReopened = try await BatchEditFixture.openModel(agent.fixture)
        let handReopened = try await BatchEditFixture.openModel(hand.fixture)
        #expect(agentReopened.manualEdits[target.url] == handReopened.manualEdits[inspected.url])
        #expect(agentReopened.settings(for: target, stock: 0) == handReopened.settings(for: inspected, stock: 0))
        #expect(agentReopened.manualEdits[target.url]?.adjustments.exposureEV == 0.75)
    }

    @Test func shownFrameEditsKeepCompareToAuto() async throws {
        let hand = try await BatchEditFixture.open()
        defer { hand.remove() }
        let agent = try await BatchEditFixture.open()
        defer { agent.remove() }
        let handFrame = hand.frames[0], agentFrame = agent.frames[0]
        try await hand.openInspector(on: handFrame)
        try await agent.openInspector(on: agentFrame)
        let initial = try ManualAdjustments(exposureEV: 0.25)
        for (fixture, frame) in [(hand, handFrame), (agent, agentFrame)] {
            fixture.manager.beginUndoGrouping()
            #expect(fixture.model.setManualAdjustments(initial, for: frame))
            fixture.manager.endUndoGrouping()
            fixture.model.isComparingAuto = true
        }

        hand.manager.beginUndoGrouping()
        #expect(hand.model.setManualAdjustments(try ManualAdjustments(exposureEV: 0.75), for: handFrame))
        hand.manager.endUndoGrouping()
        let batch = try await agent.adjust([agent.reference(agentFrame)], ["light": .object(["exposure": .number(0.75)])])
        #expect(try agent.outcomes(batch).first?["outcome"] == .string("applied"))
        #expect(hand.model.manualAdjustments(for: handFrame) == agent.model.manualAdjustments(for: agentFrame))
        #expect(hand.model.isComparingAuto)
        #expect(agent.model.isComparingAuto == hand.model.isComparingAuto)

        let source = hand.frames[1]
        let clipboard = AdjustmentsClipboard(source: source.url, sourceName: source.name, origin: .auto,
            adjustments: try ManualAdjustments(exposureEV: 1), maskNotes: .none, frameControls: FrameControls())
        let paste = try #require(hand.model.paste(clipboard, parts: .light, to: [handFrame], batch: false))
        #expect(await paste.value?.pasted == [handFrame.url])
        #expect(!hand.model.isComparingAuto)
        try await hand.model.flushManualSaves()
    }

    @Test func validatesAnOffsetFromEachFramesCurrentValue() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let first = fixture.frames[0], second = fixture.frames[1]
        _ = try await fixture.adjust([fixture.reference(first)], ["light": .object(["exposure": .integer(5)])])
        let result = try await fixture.adjust([fixture.reference(first), fixture.reference(second)], [
            "light_offset": .object(["exposure": .number(0.5)]), "presence": .object(["clarity": .integer(20)]),
        ])
        let outcomes = try fixture.outcomes(result)
        #expect(outcomes[0]["code"] == .string("out_of_range"))
        #expect(outcomes[0]["field"] == .string("arguments.light_offset.exposure"))
        #expect(outcomes[0]["minimum"] == .number(-10))
        #expect(outcomes[0]["maximum"] == .number(0))
        #expect(outcomes[0]["next"] == .string("Use an offset from -10.0 to 0.0 for this frame."))
        #expect(fixture.model.manualAdjustments(for: first).presence.clarity == 0)
        #expect(outcomes[1]["outcome"] == .string("applied"))
        #expect(fixture.model.manualAdjustments(for: second).presence.clarity == 20)
    }

    @Test func balanceMatchesTheInspectorsSlidersAndOffsetsAddToEachFrame() async throws {
        let hand = try await BatchEditFixture.open(), agent = try await BatchEditFixture.open()
        defer { hand.remove(); agent.remove() }
        let handFrame = hand.frames[0]
        try await hand.openInspector(on: handFrame)
        hand.model.beginManualGesture(for: handFrame)
        _ = hand.model.setManualAdjustments(.identity.settingBalance(PrintBalance(warmth: 12)), for: handFrame)
        hand.model.endManualGesture(for: handFrame)

        let first = agent.frames[0], second = agent.frames[1]
        let result = try await agent.adjust([agent.reference(first)], ["balance": .object(["warmth": .integer(12)])])
        #expect(try agent.outcomes(result)[0]["outcome"] == .string("applied"))
        #expect(agent.manager.undoActionName == "Agent: Warmth on 1 Frame")
        #expect(agent.model.manualAdjustments(for: first) == hand.model.manualAdjustments(for: handFrame))
        #expect(agent.model.manualAdjustments(for: first).balance == PrintBalance(warmth: 12))

        _ = try await agent.adjust([agent.reference(first), agent.reference(second)],
                                   ["balance_offset": .object(["warmth": .integer(-5), "magenta": .number(2.1)])])
        #expect(agent.model.manualAdjustments(for: first).balance == PrintBalance(warmth: 7, magenta: 2.1))
        #expect(agent.model.manualAdjustments(for: second).balance == PrintBalance(warmth: -5, magenta: 2.1))
        #expect(agent.manager.undoActionName == "Agent: Balance on 2 Frames")
        agent.manager.undo()
        #expect(agent.model.manualAdjustments(for: first).balance == PrintBalance(warmth: 12))
        #expect(agent.model.manualAdjustments(for: second).balance.isNeutral)

        let far = try await agent.adjust([agent.reference(first)], ["balance_offset": .object(["warmth": .integer(90)])])
        let refused = try agent.outcomes(far)[0]
        #expect(refused["code"] == .string("out_of_range") && refused["field"] == .string("arguments.balance_offset.warmth"))
        #expect(refused["minimum"] == .number(-112) && refused["maximum"] == .number(88))
    }

    @Test func balanceIsRefusedOnABlackAndWhiteStockTheFrameHasOrIsGiven() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model
        let gray = try #require(MonochromeFilm.stocks.first)
        installAgentTestStocks([gray], in: model)
        let index = try #require(model.installedStocks.firstIndex { $0.id == gray.id })
        let revision = try #require(AgentReferences.stockRevision(gray, renderDigest: model.stockDigests[index]))
        let frame = fixture.frames[0]
        let look: AgentValue = .object(["stock": .object(["id": .string(gray.id), "revision": .string(revision)])])
        let balance: AgentValue = .object(["magenta": .integer(4)])
        let advice = AgentResultBuilder.RefusalAdvice.balanceOnMonochrome.rawValue

        let given = try fixture.outcomes(await fixture.adjust([fixture.reference(frame)], ["look": look, "balance": balance]))[0]
        #expect(given["code"] == .string("invalid_arguments") && given["field"] == .string("arguments.balance"))
        #expect(given["next"] == .string(advice))
        #expect(model.frameControls(frame).isEmpty && model.manualAdjustments(for: frame).isIdentity)

        model.setRestoredFrameControls(FrameControls(stock: gray.id), url: frame.url)
        let offset = try fixture.outcomes(await fixture.adjust([fixture.reference(frame)], ["balance_offset": balance]))[0]
        #expect(offset["code"] == .string("invalid_arguments") && offset["field"] == .string("arguments.balance_offset"))
        #expect(model.manualAdjustments(for: frame).isIdentity)
    }

    @Test func aFrameNamesTheEditedPartsAStageOneReaderCannotSee() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frames[0]
        func parts() throws -> [AgentEditedPart] {
            guard case .array(let names) = AgentResultBuilder.editedParts(of: frame, in: model) else { throw AgentCode.internalError }
            return try names.map { name in
                let raw = try agentTestString(name)
                return try #require(AgentEditedPart(rawValue: raw))
            }
        }
        func edit(_ patch: AgentObject) async throws {
            let result = try fixture.outcomes(await fixture.adjust([fixture.reference(frame)], patch))[0]
            #expect(result["outcome"] == .string("applied"), "\(result)")
        }
        // Other tests save the roll's output, and a frame's own grain is dropped where it is the roll's.
        let grain: OutputSettings.Grain = model.output.grain == .off ? .natural : .off
        #expect(try parts().isEmpty)
        try await edit([
            "lens": .object(["vignetting": .object(["amount": .integer(-12)])]),
            "geometry": .object(["crop": .object(["x": .number(0.1), "y": .number(0.1), "width": .number(0.8), "height": .number(0.8)])]),
        ])
        #expect(try parts() == [.lens, .geometry])

        try await edit([
            "light": .object(["contrast": .integer(3)]), "presence": .object(["clarity": .integer(3)]),
            "balance": .object(["warmth": .integer(3)]), "look": .object(["grain": .string(grain.rawValue)]),
            "curves": .object(["red": .object(["regions": .object(["lights": .integer(3)])])]),
        ])
        #expect(try parts() == [.light, .presence, .balance, .curves, .lens, .geometry, .look])
        var masked = try #require(model.manualEdits[frame.url])
        masked.adjustments = .identity.settingMasks(try MaskSet(masks: [
            Mask(components: [MaskComponent(shape: .linear(.init(full: .init(x: 0, y: 0), zero: .init(x: 1, y: 1))))]),
        ]))
        model.manualEdits[frame.url] = masked
        #expect(try parts() == [.masks, .look])
    }

    @Test func numbersComeBackAsTheyWereSet() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[0]
        let set: AgentObject = [
            "light": .object(["exposure": .number(0.1), "contrast": .number(-7.3)]),
            "presence": .object(["texture": .number(33.3)]), "balance": .object(["warmth": .number(1.7)]),
            "curves": .object(["tone": .object(["regions": .object(["lights": .number(4.1)])])]),
            "lens": .object(["vignetting": .object(["amount": .number(-12.6)])]),
            "geometry": .object(["straighten": .number(0.7),
                                 "crop": .object(["x": .number(0.1), "y": .number(0.15), "width": .number(0.6), "height": .number(0.55)])]),
        ]
        _ = try await fixture.adjust([fixture.reference(frame)], set)
        let read = try await fixture.read(frame)
        func value(_ path: String...) throws -> AgentValue? {
            try path.dropLast().reduce(read) { try agentTestObject($0[$1]) }[path.last!]
        }
        #expect(try value("light", "exposure") == .number(0.1))
        #expect(try value("light", "contrast") == .number(-7.3))
        #expect(try value("presence", "texture") == .number(33.3))
        #expect(try value("balance", "warmth") == .number(1.7))
        #expect(try value("curves", "tone", "regions", "lights") == .number(4.1))
        #expect(try value("lens", "vignette") == .number(-12.6))
        #expect(try value("geometry", "straighten") == .number(0.7))
        #expect(try value("geometry", "crop", "x") == .number(0.1) && value("geometry", "crop", "height") == .number(0.55))
        #expect(String(decoding: try JSONEncoder().encode(read), as: UTF8.self).contains(/\d\.\d{12}/) == false)

        _ = try await fixture.adjust([fixture.reference(frame)], ["light": .object(["exposure": .number(4.9)])])
        let far = try fixture.outcomes(await fixture.adjust([fixture.reference(frame)], ["light_offset": .object(["exposure": .integer(1)])]))[0]
        #expect(far["minimum"] == .number(-9.9) && far["maximum"] == .number(0.1))
        let edge = try await fixture.adjust([fixture.reference(frame)], ["light_offset": .object(["exposure": .number(0.1)])])
        #expect(try fixture.outcomes(edge)[0]["outcome"] == .string("applied"))
        #expect(fixture.model.manualAdjustments(for: frame).exposureEV == 5)
    }

    @Test(arguments: [1.0 / 3, 2.0 / 3, -1.0 / 7, 4.123_456_7])
    func theLimitsOfARefusedOffsetAreAccepted(exposure: Double) async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[0]
        for name in ["minimum", "maximum"] {
            _ = try await fixture.adjust([fixture.reference(frame)], ["light": .object(["exposure": .number(exposure)])])
            let far: AgentObject = ["light_offset": .object(["exposure": .number(name == "minimum" ? -10 : 10)])]
            let refused = try fixture.outcomes(await fixture.adjust([fixture.reference(frame)], far))[0]
            let limit = try #require(refused[name])
            let applied = try await fixture.adjust([fixture.reference(frame)], ["light_offset": .object(["exposure": limit])])
            #expect(try fixture.outcomes(applied)[0]["outcome"] == .string("applied"), "\(name) \(limit)")
            #expect(abs(abs(fixture.model.manualAdjustments(for: frame).exposureEV) - 5) < 0.00001)
        }
    }

    @Test func curvesAndHuePairsReplaceWholeAndLookFollowsTheRollAgain() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[1]
        let reference = try fixture.reference(frame)
        let narrow: AgentValue = .object(["defringe": .object(["purple_hue": .object(["low": .integer(75), "high": .integer(80)])])])
        let rejected = try await fixture.adjust([reference], ["lens": narrow])
        #expect(rejected.code == .outOfRange)
        #expect(try fixture.reference(frame) == reference)
        let patch: AgentObject = [
            "curves": .object(["tone": .object(["points": .array([
                .object(["input": .integer(0), "output": .integer(0)]),
                .object(["input": .integer(120), "output": .integer(130)]),
                .object(["input": .integer(255), "output": .integer(255)]),
            ])])]),
            "lens": .object(["defringe": .object([
                "purple_hue": .object(["low": .integer(75), "high": .integer(95)]), "purple_amount": .integer(10),
            ])]),
            "look": .object(["rated_at": .integer(1), "halation": .integer(80)]),
        ]
        let applied = try await fixture.adjust([reference], patch)
        #expect(try fixture.outcomes(applied).first?["save"] == .string("saved"))
        let edit = try #require(fixture.model.manualEdits[frame.url])
        #expect(edit.adjustments.curves.tone.points.map(\.output) == [0, 130, 255])
        #expect(edit.adjustments.lens.defringe.purpleHue == 75...95)
        #expect(edit.baseline.controls.ratedAt == .oneStopOver)
        #expect(fixture.model.frameControls(frame).halation == 80)
        let before = try fixture.reference(frame)
        let result = try await fixture.adjust([before], ["look": .object([
            "rated_at": .integer(Int64(fixture.model.controls.ratedAt.rawValue)), "halation": .null,
        ])])
        #expect(try fixture.outcomes(result).first?["save"] == .string("saved"))
        #expect(fixture.model.frameControls(frame).isEmpty)
        fixture.manager.undo()
        #expect(fixture.model.frameControls(frame).halation == 80)
        #expect(try fixture.reference(frame) != before)
        try await fixture.model.flushManualSaves()
    }

    @Test func duplicateAndOverLimitCallsDoNotWrite() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let target = try fixture.reference(fixture.frames[0])
        let patch: AgentObject = ["light": .object(["exposure": .integer(2)])]
        let duplicate = try await fixture.adjust([target, target], patch)
        #expect(duplicate.code == .invalidArguments)
        let oversize = try await fixture.adjust(Array(repeating: target, count: AgentCatalogue.adjustmentBatchLimit + 1), patch)
        #expect(oversize.code == .tooLarge)
        #expect(oversize.fields["field"] == .string("arguments.references"))
        #expect(oversize.fields["limit"] == .integer(Int64(AgentCatalogue.adjustmentBatchLimit)))
        let descriptor = try #require(AgentCatalogue.tools(at: .two).first { $0.name == "adjust_frames" })
        let projected = AgentResultBuilder.build(oversize, for: descriptor, stage: .two)
        #expect(projected.fields["field"] == oversize.fields["field"])
        #expect(projected.fields["limit"] == oversize.fields["limit"])
        #expect(fixture.state.changes.isEmpty && !fixture.manager.canUndo)
    }

    @Test func defaultFilmChoicesFollowTheRollWithoutOwningOverrides() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frames[0]
        try #require(model.controls.monochromeFilter == nil && model.controls.paperGrade == nil)
        let before = try fixture.reference(frame)
        let result = try await fixture.adjust([before], ["look": .object([
            "monochrome_filter": .string("none"), "paper_grade": .integer(2),
        ])])
        #expect(try fixture.outcomes(result).first?["outcome"] == .string("unchanged"))
        #expect(model.frameControls(frame).isEmpty)
        #expect(try fixture.reference(frame) == before)
        #expect(!fixture.manager.canUndo)
    }

    @Test(arguments: [false, true])
    func stockBatchSkipsAFrameThatWouldKeepAnOlderPin(mixed: Bool) async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, target = fixture.frames[0], peer = fixture.frames[1]
        let installed = model.installedStocks, index = installed.count
        let stockID = "pin-test"
        func install(midGray: Float) {
            let custom = Stock(id: stockID, displayName: "Pin Test", status: "synthetic", boxSpeed: 200,
                densityRange: 2.5, negative: LUT3D.identity(size: 2, encoding: LogEncoding(midGray: midGray)),
                print: LUT3D.identity(size: 2), origin: .userImported, hasSpec: true)
            let stocks = installed + [custom]
            model.films?.reloadStocks(stocks)
            model.stockDigests = stocks.map(\.digest)
            model.stockVersion += 1
        }
        install(midGray: 0.18)
        model.setStock(index, for: target)
        let seed = try await fixture.adjust([fixture.reference(target)], ["light": .object(["exposure": .number(0.25)])])
        try #require(fixture.outcomes(seed).first?["save"] == .string("saved"))
        let edit = try #require(model.manualEdits[target.url])
        try #require(edit.baseline.stockID == stockID)
        model.setStock(nil, for: target)
        install(midGray: 0.2)
        try await model.flushManualSaves()
        let digest = model.stockDigests[index]
        try #require(edit.baseline.stockDigest != digest && model.adjustmentIssue(for: target) == nil)
        let revision = try #require(AgentReferences.stockRevision(model.installedStocks[index], renderDigest: digest))
        let before = try fixture.reference(target)
        let own = model.frameControls(target)
        let count = model.agentEdits.changeCount(for: target.url)
        let recipeURL = RecipeStore.besideRaw(target.url)
        let recipe = try Data(contentsOf: recipeURL)
        let steps = fixture.state.changes.count
        fixture.manager.removeAllActions()

        let references = mixed ? [before, try fixture.reference(peer)] : [before]
        let result = try await fixture.adjust(references, ["look": .object([
            "stock": .object(["id": .string(stockID), "revision": .string(revision)]),
        ])])
        let outcomes = try fixture.outcomes(result)
        #expect(outcomes.first?["code"] == .string("not_ready"))
        #expect(outcomes.first?["reason"] == .string("baseline_outdated"))
        #expect(outcomes.first?["reference"] == before.value)
        #expect(model.adjustmentIssue(for: target) == nil)
        #expect(model.manualEdits[target.url] == edit && model.frameControls(target) == own)
        #expect(model.agentEdits.changeCount(for: target.url) == count)
        #expect(try fixture.reference(target) == before)
        #expect(try Data(contentsOf: recipeURL) == recipe)
        if mixed {
            #expect(outcomes.last?["save"] == .string("saved"))
            #expect(model.frameControls(peer).stock == stockID)
            #expect(model.adjustmentIssue(for: peer) == nil)
            #expect(fixture.state.changes.count == steps + 1 && fixture.state.changes.last?.frames == [peer.url])
            #expect(fixture.manager.undoActionName == "Agent: Look on 1 Frame")
            fixture.manager.undo()
            #expect(model.frameControls(peer).stock == nil)
            #expect(try fixture.reference(target) == before)
            try await model.flushManualSaves()
        } else {
            #expect(result.fields["step_id"] == nil && fixture.state.changes.count == steps)
            #expect(!fixture.manager.canUndo)
        }
    }

    @Test func aNonStockBatchKeepsRefusingAnAlreadyUnrenderablePin() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frames[0]
        let seed = try await fixture.adjust([fixture.reference(frame)], ["light": .object(["exposure": .integer(1)])])
        try #require(fixture.outcomes(seed).first?["save"] == .string("saved"))
        model.stockDigests[model.stockIndex(for: frame)] = String(repeating: "b", count: 64)
        try #require(model.adjustmentIssue(for: frame) != nil)
        fixture.manager.removeAllActions()
        let before = try fixture.reference(frame)
        let savedRevision = model.editRevision
        let result = try await fixture.adjust([before], ["light": .object(["exposure": .integer(2)])])
        let skipped = try #require(fixture.outcomes(result).first)
        #expect(skipped["code"] == .string("not_ready") && skipped["reason"] == .string("baseline_outdated"))
        #expect(skipped["reference"] == before.value)
        #expect(model.manualAdjustments(for: frame).exposureEV == 1)
        #expect(try fixture.reference(frame) == before)
        #expect(model.editRevision == savedRevision && !fixture.manager.canUndo)
    }

    @Test func aLensBatchSavesTheFramesExistingRemoval() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frames[0]
        try await fixture.openInspector(on: frame)
        let side = PatchRef.sideRange.lowerBound
        let alpha = [UInt8](repeating: 255, count: side * side)
        let patch = try RemovalPatch(box: .init(x: 0, y: 0, width: side, height: side), width: side, height: side,
                                     rgb: Array(repeating: 0.5, count: side * side * 3),
                                     objectAlpha: alpha, effectsAlpha: alpha)
        let removal = Removal(patch: try PatchStore(library: fixture.fixture.library).store(patch))
        let initial = try ManualAdjustments.identity.settingRemovals([removal])
        fixture.manager.beginUndoGrouping()
        try #require(model.setManualAdjustments(initial, for: frame))
        fixture.manager.endUndoGrouping()
        try await model.flushManualSaves()

        let result = try await fixture.adjust([fixture.reference(frame)], ["lens": .object([
            "vignetting": .object(["amount": .integer(30)]),
        ])])
        #expect(try fixture.outcomes(result).first?["save"] == .string("saved"))
        let reopened = try await BatchEditFixture.openModel(fixture.fixture)
        let values = reopened.manualAdjustments(for: frame)
        #expect(values.lens.vignetting.amount == 30)
        #expect(values.removals == [removal])
    }

    @Test func maximumBatchAppliesAndSavesEveryFrame() async throws {
        let fixture = try await BatchEditFixture.open(count: AgentCatalogue.adjustmentBatchLimit)
        defer { fixture.remove() }
        let references = try fixture.frames.map(fixture.reference)
        let clock = ContinuousClock(), start = clock.now
        let result = try await fixture.adjust(references, ["light_offset": .object(["exposure": .number(0.25)])], deadline: .seconds(20))
        let outcomes = try fixture.outcomes(result)
        #expect(outcomes.count == AgentCatalogue.adjustmentBatchLimit)
        #expect(outcomes.allSatisfy { $0["save"] == .string("saved") })
        print("P15 batch \(outcomes.count) fixture frames to save receipts: \(start.duration(to: clock.now))")
    }

    @Test func onlyReadyFramesWriteBeforeDeadline() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let ready = fixture.frames[0], waiting = fixture.frames[1]
        _ = try await fixture.adjust([fixture.reference(ready)], ["light": .object(["exposure": .number(0.25)])])
        try fixture.replaceRaw(on: waiting)
        let pressure = BatchMeasurementHold()
        fixture.model.measureFrame = { await pressure.measure($0) }
        defer { pressure.release() }
        let result = try await fixture.adjust([fixture.reference(ready), fixture.reference(waiting)],
            ["light": .object(["exposure": .integer(1)])], deadline: .milliseconds(480))
        let outcomes = try fixture.outcomes(result)
        #expect(pressure.entered)
        #expect(outcomes[0]["outcome"] == .string("applied"))
        #expect(outcomes[1]["code"] == .string("timed_out"))
        #expect(outcomes[1]["next"] == .string("Wait for Argent to prepare this frame's RAW, then read this frame again."))
        pressure.release()
        await Task.yield()
        #expect(fixture.model.manualEdits[waiting.url] == nil)
        try await fixture.model.flushManualSaves()
    }

    @Test func restoringTheRollBlocksEveryBatchWrite() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[0]
        await fixture.model.prepareManualAdjustments(for: frame)
        let reference = try fixture.reference(frame)
        fixture.model.isRestoringManual = true
        defer { fixture.model.isRestoringManual = false }
        await #expect(throws: AgentCode.notReady) {
            try await fixture.adjust([reference], ["light": .object(["exposure": .integer(1)])])
        }
        #expect(fixture.model.manualEdits[frame.url] == nil && fixture.state.changes.isEmpty)
        #expect(!fixture.manager.canUndo)
        #expect(try fixture.reference(frame) == reference)
    }

    @Test func undoKeepsALiveSliderOnAFrameItRestores() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let shown = fixture.frames[0], other = fixture.frames[1]
        try await fixture.openInspector(on: shown)
        let result = try await fixture.adjust([fixture.reference(shown), fixture.reference(other)],
                                              ["light": .object(["exposure": .integer(1)])])
        #expect(try fixture.outcomes(result).count == 2)
        fixture.model.beginLightAdjusting(for: shown)
        fixture.model.moveLight(.light(.contrast), to: 20, for: shown)
        let selection = fixture.model.selected
        fixture.manager.undo()
        #expect(fixture.model.lightAdjusting == shown.url && fixture.model.selected == selection)
        #expect(fixture.model.shownFrame == shown)
        #expect(fixture.model.manualEdits[other.url] == nil)
        fixture.model.endLightAdjusting(for: shown)
        #expect(fixture.model.manualAdjustments(for: shown).exposureEV == 0)
        #expect(fixture.model.manualAdjustments(for: shown).contrast == 20)
        try await fixture.model.flushManualSaves()
    }

    @Test func undoRestoresAnotherCurveWhileThePersonKeepsDragging() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[0]
        try await fixture.openInspector(on: frame)
        let patch: AgentObject = ["curves": .object(["tone": .object(["regions": .object(["shadows": .integer(20)])])])]
        let result = try await fixture.adjust([fixture.reference(frame)], patch)
        #expect(try fixture.outcomes(result).first?["outcome"] == .string("applied"))
        let model = fixture.model
        let editedBlue = try ChannelCurve.identity.setting(.lights, to: 15)
        model.beginManualGesture(for: frame)
        let values = model.manualAdjustments(for: frame)
        model.setManualAdjustments(values.settingCurves(try values.curves.setting(.blue, to: editedBlue)), for: frame)
        fixture.manager.undo()
        #expect(model.manualGestures[frame.url] != nil)
        #expect(model.manualAdjustments(for: frame).curves.tone == .identity)
        #expect(model.manualAdjustments(for: frame).curves.blue == editedBlue)
        fixture.manager.beginUndoGrouping()
        model.endManualGesture(for: frame)
        fixture.manager.endUndoGrouping()
        try await model.flushManualSaves()
    }

    @Test func batchUndoKeepsADraftMaskOutOfTheCommittedEdit() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frames[0]
        try await fixture.openInspector(on: frame)
        let result = try await fixture.adjust([fixture.reference(frame)], ["light": .object(["exposure": .integer(1)])])
        #expect(try fixture.outcomes(result).first?["outcome"] == .string("applied"))

        let shape = MaskShape.linear(.init(full: .init(x: 0.3, y: 0.3), zero: .init(x: 0.6, y: 0.6)))
        try #require(model.beginDrawnShape(shape, tool: .linear, operation: nil, for: frame) != nil)
        let draft = try #require(model.masks(for: frame).first)
        fixture.manager.undo()

        #expect(model.masks(for: frame) == [draft])
        #expect(model.manualAdjustments(for: frame).exposureEV == 0)
        #expect(AgentReferences.committedEdit(for: frame, in: model) == nil)
        model.cancelManualGesture(for: frame)
        try await model.flushManualSaves()
        #expect(model.masks(for: frame).isEmpty)
        let reopened = try await BatchEditFixture.openModel(fixture.fixture)
        #expect(reopened.masks(for: frame).isEmpty)
    }

    @Test func redoUnderAFirstGradientSavesTheRestoredAutoPin() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frames[0]
        let original = model.controls(for: frame).ratedAt
        let rating: RollControls.RatedAt = original == .oneStopOver ? .boxSpeed : .oneStopOver
        let result = try await fixture.adjust([fixture.reference(frame)],
            ["look": .object(["rated_at": .integer(Int64(rating.rawValue))])])
        #expect(try fixture.outcomes(result).first?["save"] == .string("saved"))
        try await fixture.openInspector(on: frame)
        let shape = MaskShape.linear(.init(full: .init(x: 0.3, y: 0.3), zero: .init(x: 0.6, y: 0.6)))
        try #require(model.beginDrawnShape(shape, tool: .linear, operation: nil, for: frame) != nil)
        let draft = try #require(model.masks(for: frame).first)
        let pin = try #require(model.manualEdits[frame.url]?.baseline)
        #expect(pin.controls.ratedAt == rating)

        fixture.manager.undo()
        #expect(model.manualGestures[frame.url] != nil)
        #expect(model.manualEdits[frame.url]?.baseline.controls.ratedAt == original)
        fixture.manager.redo()
        #expect(model.manualGestures[frame.url] != nil)
        #expect(model.masks(for: frame) == [draft])
        #expect(model.controls(for: frame).ratedAt == rating)

        fixture.manager.beginUndoGrouping()
        model.endManualGesture(for: frame)
        fixture.manager.endUndoGrouping()
        try await model.flushManualSaves()
        let reopened = try await BatchEditFixture.openModel(fixture.fixture)
        #expect(reopened.masks(for: frame) == [draft])
        #expect(reopened.controls(for: frame).ratedAt == rating)
        #expect(reopened.manualEdits[frame.url]?.baseline == pin)
    }

    @Test(arguments: [false, true])
    func batchCurveHistorySavesOnlyTheHeldPointOverTheRestoredCurve(redo: Bool) async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[0], model = fixture.model
        try await fixture.openInspector(on: frame)
        let black = try CurvePoint(input: 0, output: 20)
        let middle = try CurvePoint(input: 120, output: 180)
        let white = try CurvePoint(input: 255, output: 255)
        let result = try await fixture.adjustTonePoints([ChannelCurve.identity.points[0], middle, white], on: frame)
        #expect(try fixture.outcomes(result).first?["save"] == .string("saved"))
        let curves = model.manualAdjustments(for: frame).curves
        model.beginManualGesture(for: frame)
        model.setToneCurves(try curves.setting(.tone, to: curves.tone.setting(points: [black, middle, white])), for: frame)

        fixture.manager.undo()
        #expect(model.manualGestures[frame.url] != nil)
        #expect(model.manualAdjustments(for: frame).curves.tone.points == [black, white])
        if redo {
            fixture.manager.redo()
            #expect(model.manualGestures[frame.url] != nil)
            #expect(model.manualAdjustments(for: frame).curves.tone.points == [black, middle, white])
        }
        fixture.manager.beginUndoGrouping()
        model.endManualGesture(for: frame)
        fixture.manager.endUndoGrouping()
        try await model.flushManualSaves()
        let reopened = try await BatchEditFixture.openModel(fixture.fixture)
        #expect(reopened.manualAdjustments(for: frame).curves.tone.points == (redo ? [black, middle, white] : [black, white]))
    }

    enum RestoredCurve: CaseIterable { case withoutThePoint, sameInput, full }

    @Test(arguments: RestoredCurve.allCases)
    func batchCurveHistoryKeepsTheHeldInteriorPoint(restore: RestoredCurve) async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[0], model = fixture.model
        try await fixture.openInspector(on: frame)
        let black = ChannelCurve.identity.points[0], white = ChannelCurve.identity.points[1]
        let existing: [CurvePoint] = switch restore {
        case .withoutThePoint: []
        case .sameInput: [try CurvePoint(input: 31, output: 40)]
        case .full: try (1...30).map { try CurvePoint(input: $0, output: $0 + 10) }
        }
        if !existing.isEmpty {
            fixture.manager.beginUndoGrouping()
            model.setToneCurves(try ToneCurves.identity.setting(.tone, to: .init(points: [black] + existing + [white])), for: frame)
            fixture.manager.endUndoGrouping()
            try await model.flushManualSaves()
        }
        let agentPoint = try CurvePoint(input: 120, output: 180)
        let otherAgentPoint = try CurvePoint(input: 170, output: 200)
        let held = try CurvePoint(input: 31, output: 80)
        let result = try await fixture.adjustTonePoints([black, agentPoint, otherAgentPoint, white], on: frame)
        #expect(try fixture.outcomes(result).first?["save"] == .string("saved"))
        let curves = model.manualAdjustments(for: frame).curves
        model.beginManualGesture(for: frame)
        model.setToneCurves(try curves.setting(.tone, to: curves.tone.setting(points: [black, held, otherAgentPoint, white])), for: frame)

        fixture.manager.undo()
        let expectedUndo = [black] + (restore == .full ? Array(existing.dropLast()) : []) + [held, white]
        #expect(model.manualGestures[frame.url] != nil)
        #expect(model.manualAdjustments(for: frame).curves.tone.points == expectedUndo)
        fixture.manager.redo()
        #expect(model.manualGestures[frame.url] != nil)
        #expect(model.manualAdjustments(for: frame).curves.tone.points == [black, held, otherAgentPoint, white])

        fixture.manager.beginUndoGrouping()
        model.endManualGesture(for: frame)
        fixture.manager.endUndoGrouping()
        try await model.flushManualSaves()
        let reopened = try await BatchEditFixture.openModel(fixture.fixture)
        #expect(reopened.manualAdjustments(for: frame).curves.tone.points == [black, held, otherAgentPoint, white])
    }

    enum NativeCurveHistory: CaseIterable { case plain, undo, undoAndRedo }

    @Test(arguments: NativeCurveHistory.allCases)
    func nativeCurveDragFollowsItsHeldPointThroughHistory(history: NativeCurveHistory) async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[0], model = fixture.model
        try await fixture.openInspector(on: frame)
        fixture.manager.groupsByEvent = false
        let black = ChannelCurve.identity.points[0], white = ChannelCurve.identity.points[1]
        let added = try CurvePoint(input: 60, output: 75)
        let pressed = try CurvePoint(input: 140, output: 155)
        let dragged = try CurvePoint(input: 150, output: 125)
        let released = try CurvePoint(input: 156, output: 120)
        if history == .plain {
            fixture.manager.beginUndoGrouping()
            model.setToneCurves(try ToneCurves.identity.setting(.tone, to: .init(points: [black, pressed, white])), for: frame)
            fixture.manager.endUndoGrouping()
        } else {
            let result = try await fixture.adjustTonePoints([black, added, pressed, white], on: frame)
            #expect(try fixture.outcomes(result).first?["save"] == .string("saved"))
        }
        let initial = model.manualAdjustments(for: frame).curves.tone

        let next = try CurvePoint(input: 153, output: 123)
        try await withNativeCurveGraph(model, frame: frame, showing: initial) { window, graph in
            window.events = [
                { window.pointer(.leftMouseDragged, to: dragged, on: graph) },
                {
                    #expect(model.manualGestures[frame.url] != nil)
                    if history != .plain {
                        fixture.manager.undo()
                        #expect(model.manualGestures[frame.url] != nil)
                        #expect(model.manualAdjustments(for: frame).curves.tone.points == [black, dragged, white])
                    }
                    return window.pointer(.leftMouseDragged, to: next, on: graph)
                },
                {
                    #expect(model.manualAdjustments(for: frame).curves.tone.points == [black, next, white])
                    if history == .undoAndRedo {
                        fixture.manager.redo()
                        #expect(model.manualGestures[frame.url] != nil)
                        #expect(model.manualAdjustments(for: frame).curves.tone.points == [black, added, next, white])
                    }
                    fixture.manager.beginUndoGrouping()
                    return window.pointer(.leftMouseUp, to: released, on: graph)
                },
            ]
            graph.mouseDown(with: window.pointer(.leftMouseDown, to: pressed, on: graph))
            try #require(window.events.isEmpty && fixture.manager.groupingLevel == 1)
            fixture.manager.endUndoGrouping()
        }

        let expected = history == .undoAndRedo ? [black, added, released, white] : [black, released, white]
        #expect(model.manualGestures[frame.url] == nil)
        #expect(model.manualAdjustments(for: frame).curves.tone.points == expected)
        if history == .plain {
            fixture.manager.undo()
            #expect(model.manualAdjustments(for: frame).curves.tone == initial)
            fixture.manager.redo()
            #expect(model.manualAdjustments(for: frame).curves.tone.points == expected)
        }
        try await model.flushManualSaves()
        let reopened = try await BatchEditFixture.openModel(fixture.fixture)
        #expect(reopened.manualAdjustments(for: frame).curves.tone.points == expected)
    }

    enum CurvePressHistory: CaseIterable { case fullClick, shortClick, removedThenMove, shiftedThenMove, restoredOutputThenMove, redoThenMove }

    @Test(arguments: CurvePressHistory.allCases)
    func nativeCurvePressFollowsHistoryBeforeTheFirstMove(history: CurvePressHistory) async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[0], model = fixture.model
        try await fixture.openInspector(on: frame)
        fixture.manager.groupsByEvent = false
        let black = ChannelCurve.identity.points[0], white = ChannelCurve.identity.points[1]
        let extra = try CurvePoint(input: 60, output: 75)
        let pressed = try CurvePoint(input: 120, output: 180)
        let restored = try CurvePoint(input: pressed.input, output: 90)
        let moved = try CurvePoint(input: 140, output: history == .restoredOutputThenMove ? pressed.output : 160)
        let original: [CurvePoint] = switch history {
        case .fullClick:
            [black] + (try (1...30).map { try CurvePoint(input: $0, output: $0 + 10) }) + [white]
        case .shortClick, .restoredOutputThenMove: [black, restored, white]
        case .shiftedThenMove: [black, pressed, white]
        case .removedThenMove, .redoThenMove: [black, white]
        }
        let before = try await fixture.adjustTonePoints(original, on: frame)
        let beforeOutcome = original == [black, white] ? "unchanged" : "applied"
        #expect(try fixture.outcomes(before).first?["outcome"] == .string(beforeOutcome))
        let replacement = [black, extra, pressed, white]
        let batch = try await fixture.adjustTonePoints(replacement, on: frame)
        #expect(try fixture.outcomes(batch).first?["save"] == .string("saved"))

        let click = history == .fullClick || history == .shortClick
        let writes = history == .shiftedThenMove || history == .restoredOutputThenMove || history == .redoThenMove
        var revisionAfterUndo: UInt64?
        var redoAfterUndo: String?
        try await withNativeCurveGraph(model, frame: frame, showing: model.manualAdjustments(for: frame).curves.tone) { window, graph in
            window.events = [{
                #expect(model.manualGestures[frame.url] != nil)
                fixture.manager.undo()
                #expect(model.manualGestures[frame.url] != nil)
                #expect(model.manualAdjustments(for: frame).curves.tone.points == original)
                #expect(fixture.manager.canRedo)
                revisionAfterUndo = model.editRevision
                redoAfterUndo = fixture.manager.redoActionName
                // Closing even an empty explicit group clears Redo. Use AppKit's per-event grouping for the no-op cases.
                if !writes { fixture.manager.groupsByEvent = true }
                let point = click || history == .redoThenMove ? pressed : moved
                return window.pointer(click ? .leftMouseUp : .leftMouseDragged, to: point, on: graph)
            }]
            if history == .redoThenMove {
                window.events.append {
                    fixture.manager.redo()
                    #expect(model.manualGestures[frame.url] != nil)
                    #expect(model.manualAdjustments(for: frame).curves.tone.points == replacement)
                    return window.pointer(.leftMouseDragged, to: moved, on: graph)
                }
            }
            if !click {
                window.events.append {
                    if writes { fixture.manager.beginUndoGrouping() }
                    return window.pointer(.leftMouseUp, to: moved, on: graph)
                }
            }
            graph.mouseDown(with: window.pointer(.leftMouseDown, to: pressed, on: graph))
            try #require(window.events.isEmpty && fixture.manager.groupingLevel == (writes ? 1 : 0))
            if writes { fixture.manager.endUndoGrouping() }
        }

        let expected: [CurvePoint] = switch history {
        case .shiftedThenMove: [black, moved, white]
        case .restoredOutputThenMove: [black, try CurvePoint(input: moved.input, output: restored.output), white]
        case .redoThenMove: [black, extra, moved, white]
        default: original
        }
        if !writes {
            #expect(model.editRevision == revisionAfterUndo)
            #expect(fixture.manager.canRedo && fixture.manager.redoActionName == redoAfterUndo)
        } else {
            #expect(!fixture.manager.canRedo && fixture.manager.undoActionName == "Adjust Frame")
        }
        #expect(model.manualGestures[frame.url] == nil)
        #expect(model.manualAdjustments(for: frame).curves.tone.points == expected)
        try await model.flushManualSaves()
        let reopened = try await BatchEditFixture.openModel(fixture.fixture)
        #expect(reopened.manualAdjustments(for: frame).curves.tone.points == expected)
    }

    @Test func nativeCurvePressThatAddsAPointKeepsItThroughUndo() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[0], model = fixture.model
        try await fixture.openInspector(on: frame)
        fixture.manager.groupsByEvent = false
        let black = ChannelCurve.identity.points[0], white = ChannelCurve.identity.points[1]
        let agentPoint = try CurvePoint(input: 60, output: 75)
        let newPoint = try CurvePoint(input: 90, output: 40)
        let batch = try await fixture.adjustTonePoints([black, agentPoint, white], on: frame)
        #expect(try fixture.outcomes(batch).first?["save"] == .string("saved"))

        try await withNativeCurveGraph(model, frame: frame, showing: model.manualAdjustments(for: frame).curves.tone) { window, graph in
            window.events = [{
                #expect(model.manualAdjustments(for: frame).curves.tone.points == [black, agentPoint, newPoint, white])
                fixture.manager.undo()
                #expect(model.manualAdjustments(for: frame).curves.tone.points == [black, newPoint, white])
                fixture.manager.beginUndoGrouping()
                return window.pointer(.leftMouseUp, to: newPoint, on: graph)
            }]
            graph.mouseDown(with: window.pointer(.leftMouseDown, to: newPoint, on: graph))
            try #require(window.events.isEmpty && fixture.manager.groupingLevel == 1)
            fixture.manager.endUndoGrouping()
        }
        try await model.flushManualSaves()
        let reopened = try await BatchEditFixture.openModel(fixture.fixture)
        #expect(reopened.manualAdjustments(for: frame).curves.tone.points == [black, newPoint, white])
    }

    private func withNativeCurveGraph(_ model: RollModel, frame: Frame, showing initial: ChannelCurve,
                                      _ check: (BatchCurveWindow, CurveGraphView) throws -> Void) async throws {
        _ = NSApplication.shared
        let bounds = NSRect(x: 0, y: 0, width: 300, height: 710)
        let window = BatchCurveWindow(contentRect: bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let suite = "ArgentBatchCurveTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = NSHostingView(rootView: CurveEditorView(frame: frame).environment(model)
            .defaultAppStorage(defaults).frame(width: bounds.width, height: bounds.height))
        window.contentView = host
        func findGraph(in view: NSView) -> CurveGraphView? {
            (view as? CurveGraphView) ?? view.subviews.lazy.compactMap { findGraph(in: $0) }.first
        }
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if let graph = findGraph(in: host), graph.curve == initial, graph.pointMode, graph.isEnabled { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let graph = try #require(findGraph(in: host))
        try #require(graph.curve == initial && graph.pointMode && graph.isEnabled)
        try check(window, graph)
    }

    @Test func batchUndoKeepsTheFramesOwnHalationDrag() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, held = fixture.frames[0], other = fixture.frames[1]
        try await fixture.openInspector(on: held)
        let rollHalation = model.output.halation
        let applied = rollHalation == 35 ? 36 : 35
        let dragged = rollHalation == 60 ? 61 : 60
        let result = try await fixture.adjust([fixture.reference(held), fixture.reference(other)],
            ["look": .object(["halation": .integer(Int64(applied))])])
        #expect(try fixture.outcomes(result).allSatisfy { $0["outcome"] == .string("applied") })
        model.beginHalationAdjusting(for: held)
        model.moveHalation(dragged, for: held)
        fixture.manager.undo()

        #expect(model.halationAdjusting == .frame(held.url))
        #expect(model.printedHalation == .init(target: .frame(held.url), value: dragged))
        #expect([held, other].allSatisfy { model.frameControls($0).halation == nil })
        model.endHalationAdjusting()
        #expect(model.frameControls(held).halation == dragged)
        #expect(model.frameControls(other).halation == nil)
        try await model.flushManualSaves()
    }

    @Test func batchLeavesAnUnchangedTargetAtItsCurrentRevision() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, unchanged = fixture.frames[0], changed = fixture.frames[1]
        let patch: AgentObject = ["light": .object(["exposure": .integer(1)])]
        _ = try await fixture.adjust([fixture.reference(unchanged)], patch)
        let before = try [unchanged, changed].map(fixture.reference)
        let beforeCount = model.agentEdits.changeCount(for: unchanged.url)
        let changedCount = model.agentEdits.changeCount(for: changed.url)
        let result = try await fixture.adjust(before, patch)
        let outcomes = try fixture.outcomes(result)

        #expect(outcomes.map { $0["outcome"] } == [.string("unchanged"), .string("applied")])
        #expect(fixture.state.changes.last?.frames == [changed.url])
        #expect(model.agentEdits.changeCount(for: unchanged.url) == beforeCount)
        #expect(model.agentEdits.changeCount(for: changed.url) == changedCount + 1)
        #expect(try fixture.reference(unchanged) == before[0])
        fixture.manager.undo()
        #expect(model.agentEdits.changeCount(for: unchanged.url) == beforeCount)
        #expect(try fixture.reference(unchanged) == before[0])
        try await model.flushManualSaves()
    }

    @Test func batchRefusesAReadableRawThatIsStillSettling() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[0]
        let before = try fixture.reference(frame)
        try fixture.replaceRaw(on: frame)
        #expect(FileManager.default.isReadableFile(atPath: frame.url.path))

        let result = try await fixture.adjust([before], ["light": .object(["exposure": .integer(1)])])
        let skipped = try #require(fixture.outcomes(result).first)
        #expect(skipped["code"] == .string("not_ready"))
        #expect(skipped["next"] == .string("Wait for this frame's RAW to finish changing, then read this frame again."))
        #expect(fixture.model.manualEdits[frame.url] == nil)
        #expect(fixture.state.changes.isEmpty)
    }

    @Test func lookBatchDoesNotSaveACancelledGradientOnASkippedFrame() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let held = fixture.frames[0], target = fixture.frames[1]
        try await fixture.openInspector(on: held)
        let references = try [held, target].map(fixture.reference)
        let shape = MaskShape.linear(.init(full: .init(x: 0.3, y: 0.3), zero: .init(x: 0.6, y: 0.6)))
        try #require(fixture.model.beginDrawnShape(shape, tool: .linear, operation: nil, for: held) != nil)
        #expect(fixture.model.masks(for: held).count == 1)
        let grain = fixture.model.output.grain == .natural ? "off" : "natural"
        let result = try await fixture.adjust(references, ["look": .object(["grain": .string(grain)])])
        let outcomes = try fixture.outcomes(result)
        #expect(outcomes[0]["code"] == .string("frame_busy"))
        #expect(outcomes[1]["save"] == .string("saved"))
        await fixture.model.manualSaveTasks[held.url]?.value
        fixture.model.cancelManualGesture(for: held)
        try await fixture.model.flushManualSaves()
        #expect(fixture.model.manualEdits[held.url] == nil)
        let reopened = try await BatchEditFixture.openModel(fixture.fixture)
        #expect(reopened.masks(for: held).isEmpty)
    }

    @Test func undoOfAnOffScreenFirstPinKeepsTheHeldSlider() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[1]
        let originalControls = fixture.model.controls(for: frame)
        let originalAim = fixture.model.printAim(for: frame)
        let rating: RollControls.RatedAt = originalControls.ratedAt == .oneStopOver ? .boxSpeed : .oneStopOver
        let result = try await fixture.adjust([fixture.reference(frame)], [
            "light": .object(["exposure": .integer(1)]),
            "look": .object(["rated_at": .integer(Int64(rating.rawValue))]),
        ])
        #expect(try fixture.outcomes(result).first?["outcome"] == .string("applied"))
        #expect(fixture.model.manualEdits[frame.url]?.baseline.controls.ratedAt == rating)
        try await fixture.openInspector(on: frame)
        #expect(fixture.model.visibleAutomatic[frame.url] == nil)
        fixture.model.beginLightAdjusting(for: frame)
        fixture.model.moveLight(.light(.contrast), to: 20, for: frame)
        fixture.manager.undo()
        #expect(fixture.model.lightAdjusting == frame.url)
        fixture.manager.beginUndoGrouping()
        fixture.model.endLightAdjusting(for: frame)
        fixture.manager.endUndoGrouping()
        #expect(fixture.model.manualAdjustments(for: frame).exposureEV == 0)
        #expect(fixture.model.manualAdjustments(for: frame).contrast == 20)
        try await fixture.model.flushManualSaves()
        let reopened = try await BatchEditFixture.openModel(fixture.fixture)
        #expect(reopened.manualAdjustments(for: frame).contrast == 20)
        #expect(reopened.controls(for: frame) == originalControls)
        #expect(reopened.manualEdits[frame.url]?.baseline.controls == originalControls)
        #expect(reopened.manualEdits[frame.url]?.baseline.aim == originalAim)
    }

    @Test func decimalOffsetsReachBothSliderEndpoints() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        for (index, direction) in [1.0, -1.0].enumerated() {
            let frame = fixture.frames[index]
            _ = try await fixture.adjust([fixture.reference(frame)], ["light": .object(["exposure": .number(direction * 4.8)])])
            let result = try await fixture.adjust([fixture.reference(frame)], ["light_offset": .object(["exposure": .number(direction * 0.2)])])
            #expect(try fixture.outcomes(result).first?["outcome"] == .string("applied"))
            #expect(fixture.model.manualAdjustments(for: frame).exposureEV == Float(direction * 5))
        }
    }

    @Test func clearingTheLastShownEditEndsCompareToAuto() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[0]
        try await fixture.openInspector(on: frame)
        let applied = try await fixture.adjust([fixture.reference(frame)], ["light": .object(["exposure": .number(0.25)])])
        #expect(try fixture.outcomes(applied).first?["outcome"] == .string("applied"))
        fixture.model.isComparingAuto = true
        let reset = try await fixture.adjust([fixture.reference(frame)], ["light": .object(["exposure": .integer(0)])])
        #expect(try fixture.outcomes(reset).first?["outcome"] == .string("applied"))
        #expect(fixture.model.manualEdits[frame.url] == nil)
        #expect(!fixture.model.isComparingAuto)
    }

    @Test func cancellingBatchLeavesThePersonsQueuedPaste() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let source = fixture.frames[0], pasteTarget = fixture.frames[1], waiting = fixture.frames[2]
        let clipboard = AdjustmentsClipboard(source: source.url, sourceName: source.name, origin: .auto,
            adjustments: try ManualAdjustments(exposureEV: 0.75), maskNotes: .none, frameControls: FrameControls())
        try fixture.replaceRaw(on: waiting)
        try fixture.replaceRaw(on: pasteTarget)
        let pressure = BatchMeasurementHold()
        fixture.model.measureFrame = { await pressure.measure($0) }
        defer { pressure.release() }
        let paste = try #require(fixture.model.paste(clipboard, parts: .light, to: [pasteTarget], batch: true))
        let reference = try fixture.reference(waiting)
        let call = Task { try await fixture.adjust([reference], ["light": .object(["exposure": .integer(2)])]) }
        let deadline = ContinuousClock.now + .seconds(2)
        while pressure.frames.count < 2 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(pressure.frames == Set([pasteTarget.url, waiting.url]))
        call.cancel()
        await #expect(throws: CancellationError.self) { try await call.value }
        pressure.release()
        let report = try #require(await paste.value)
        #expect(report.pasted == [pasteTarget.url])
        #expect(fixture.model.clipboardNotice?.kind == .pasted(frames: 1, skipped: 0))
        #expect(fixture.manager.undoActionName == "Paste Adjustments to 1 Frame")
        try await fixture.model.flushManualSaves()
        #expect(fixture.model.manualEdits[waiting.url] == nil)
    }
}

private final class BatchCurveWindow: NSWindow {
    var events: [() -> NSEvent] = []

    func pointer(_ type: NSEvent.EventType, at point: NSPoint) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                           windowNumber: windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                           pressure: type == .leftMouseUp ? 0 : 1)!
    }

    func pointer(_ type: NSEvent.EventType, to point: CurvePoint, on graph: CurveGraphView) -> NSEvent {
        let plot = graph.bounds.insetBy(dx: 5, dy: 5)
        let location = graph.convert(NSPoint(x: plot.minX + CGFloat(point.input) / 255 * plot.width,
                                             y: plot.maxY - CGFloat(point.output) / 255 * plot.height), to: nil)
        return pointer(type, at: location)
    }

    override func nextEvent(matching mask: NSEvent.EventTypeMask, until expiration: Date?, inMode mode: RunLoop.Mode,
                            dequeue: Bool) -> NSEvent? {
        guard mask.contains(.leftMouseUp), !events.isEmpty else { return nil }
        return events.removeFirst()()
    }
}

@MainActor
final class BatchEditFixture {
    let fixture: AgentFixtureRoll
    let model: RollModel
    let state = AgentState()
    let connection = UUID()
    let manager = UndoManager()
    let frames: [Frame]

    private init(_ fixture: AgentFixtureRoll, model: RollModel, frames: [Frame]) {
        self.fixture = fixture
        self.model = model
        self.frames = frames
        model.manualUndoManager = manager
    }

    static func openWithDamagedRecipe(_ bytes: Data = Data("{ broken".utf8)) async throws -> BatchEditFixture {
        try await open { fixture in
            let raw = fixture.roll.appendingPathComponent("DSC00001.ARW").resolvingSymlinksInPath()
            try bytes.write(to: RecipeStore.besideRaw(raw))
        }
    }

    static func open(count: Int = 8, beforeOpening: (AgentFixtureRoll) throws -> Void = { _ in },
                     measure: @escaping (Frame) async -> FilmPreviews.MeasurementOutcome = { BatchEditFixture.measure($0) }) async throws -> BatchEditFixture {
        let fixture = try AgentFixtureRoll.make()
        do {
            try beforeOpening(fixture)
            if count > 8 {
                let bytes = try Data(contentsOf: fixture.roll.appendingPathComponent("DSC00001.ARW"))
                for index in 8..<count {
                    var header = bytes
                    header.append(contentsOf: "fixture-\(index)".utf8)
                    try header.write(to: fixture.roll.appendingPathComponent("Extra\(index).ARW"))
                }
            }
            let model = try await openModel(fixture, measure: measure)
            return try BatchEditFixture(fixture, model: model, frames: #require(model.roll?.frames))
        } catch {
            try? fixture.remove()
            throw error
        }
    }

    static func openModel(_ fixture: AgentFixtureRoll,
                          measure: @escaping (Frame) async -> FilmPreviews.MeasurementOutcome = { BatchEditFixture.measure($0) }) async throws -> RollModel {
        let model = agentFixtureModel(fixture)
        model.measureFrame = measure
        await model.open(fixture.roll)
        await model.manualRestoreTask?.value
        _ = try #require(await model.settledDecision())
        return model
    }

    static func measure(_ frame: Frame) -> FilmPreviews.MeasurementOutcome {
        guard let source = SourceStamp.of(frame.url) else { return .stopped }
        let analysis = ExposureAnalysis(meanStops: -1, validWeight: 1, grayEstimate: [0, 0, 0])
        return .measured(FrameMeasurement(analysis: analysis, source: source), nil)
    }

    func openInspector(on frame: Frame) async throws {
        model.selection = frame.id
        model.showFrame()
        await model.prepareManualAdjustments(for: frame)
        let stock = model.stockIndex(for: frame)
        model.recordVisibleAutomatic(for: frame, stock: stock, aim: model.printAim(for: frame),
                                     settings: model.settings(for: frame, stock: stock))
        try #require(model.canAdjust(frame))
    }

    func replaceRaw(on frame: Frame) throws {
        var header = try Data(contentsOf: frame.url)
        header.append(0)
        try header.write(to: frame.url)
        try #require(model.forgetChangedSources())
    }

    func reference(_ frame: Frame) throws -> AgentFrameReference {
        model.manualReadySources[frame.url] = try SourceDigests.shared.digest(of: frame.url)
        let reference = try #require(state.references.reference(for: frame, in: model))
        try #require(reference.revision != nil)
        return reference
    }

    func adjust(_ references: [AgentFrameReference], _ patch: AgentObject, deadline: Duration = .seconds(4),
                checkAccess: @escaping (AgentAccess) throws(AgentCode) -> Void = { _ in }) async throws -> AgentToolResult {
        try await adjust(patch.merging(["references": .array(references.map(\.value))]) { _, new in new },
                         deadline: deadline, checkAccess: checkAccess)
    }

    func adjust(_ edits: [(AgentFrameReference, AgentObject)], beside shared: AgentObject = [:],
                deadline: Duration = .seconds(4)) async throws -> AgentToolResult {
        let entries = edits.map { reference, groups in
            AgentValue.object(groups.merging(["reference": reference.value]) { _, new in new })
        }
        return try await adjust(shared.merging(["edits": .array(entries)]) { _, new in new }, deadline: deadline)
    }

    func adjust(_ arguments: AgentObject, deadline: Duration = .seconds(4),
                checkAccess: @escaping (AgentAccess) throws(AgentCode) -> Void = { _ in }) async throws -> AgentToolResult {
        let context = try AgentToolContext(model: model, state: state, connectionID: connection,
            openingID: #require(state.references.synchronize(with: model)), stage: .two, deadline: .now + deadline,
            checkAccess: checkAccess, reportProgress: { _, _ in })
        return try await AgentToolHandler.adjustFrames.run(AgentCall(tool: "adjust_frames", arguments: arguments), context)
    }

    func read(_ frame: Frame) async throws -> AgentObject {
        let context = try AgentToolContext(model: model, state: state, connectionID: connection,
            openingID: #require(state.references.synchronize(with: model)), stage: .two, deadline: .now + .seconds(4),
            checkAccess: { _ in }, reportProgress: { _, _ in })
        let result = try await AgentToolHandler.getFrame.run(AgentCall(tool: "get_frame", arguments: ["frame": reference(frame).value]), context)
        let descriptor = try #require(AgentCatalogue.tools(at: .two).first { $0.name == "get_frame" })
        let projected = AgentResultBuilder.build(result, for: descriptor, stage: .two)
        try #require(projected.code == nil)
        return projected.fields
    }

    func outcomes(_ result: AgentToolResult) throws -> [AgentObject] {
        try #require(result.code == nil)
        let descriptor = try #require(AgentCatalogue.tools(at: .two).first { $0.name == "adjust_frames" })
        let projected = AgentResultBuilder.build(result, for: descriptor, stage: .two)
        try #require(projected.code == nil)
        guard case .array(let outcomes) = projected.fields["outcomes"] else { throw AgentCode.internalError }
        return try outcomes.map { outcome in
            guard case .object(let fields) = outcome else { throw AgentCode.internalError }
            return fields
        }
    }

    func adjustTonePoints(_ points: [CurvePoint], on frame: Frame) async throws -> AgentToolResult {
        let points = points.map { point in
            AgentValue.object(["input": .integer(Int64(point.input)), "output": .integer(Int64(point.output))])
        }
        return try await adjust([reference(frame)], ["curves": .object(["tone": .object(["points": .array(points)])])])
    }

    func remove() {
        model.analysisTask?.cancel()
        model.clearManualSession()
        try? fixture.remove()
    }
}

@MainActor
final class BatchMeasurementHold {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var released = false
    private(set) var frames: Set<URL> = []
    var entered: Bool { !frames.isEmpty }

    func measure(_ frame: Frame) async -> FilmPreviews.MeasurementOutcome {
        frames.insert(frame.url)
        if !released { await withCheckedContinuation { continuations.append($0) } }
        return Task.isCancelled ? .stopped : BatchEditFixture.measure(frame)
    }

    func release() {
        released = true
        for continuation in continuations { continuation.resume() }
        continuations.removeAll()
    }
}

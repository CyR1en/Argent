import AppKit
import ArgentAgent
@testable import ArgentApp
import ArgentCore
import ArgentRoll
import ArgentTestSupport
import Foundation
import os
import Testing

@MainActor @Suite(.serialized)
struct AgentMaskTests {
    @Test func linearGradientPinsOffScreenAndMatchesTheInspectorAfterReopen() async throws {
        let agent = try await MaskFixture.open(), hand = try await MaskFixture.open()
        defer { agent.remove(); hand.remove() }
        let frame = agent.frame, other = hand.frame
        let before = try agent.reference()
        let selected = agent.model.selected
        #expect(agent.model.shownFrame == nil)
        let added = try await agent.call(.addMask, agent.linear.merging([
            "light": .object(["exposure": .number(0.75)]),
            "amount": .integer(150), "balance": .object(["warmth": .integer(20)]),
        ]) { _, new in new }, reference: before)
        #expect(added.fields["next"] == nil)
        #expect(added.fields["save"] == .string("saved"))
        #expect(added.fields["published"] == .bool(true))
        #expect(try agent.record(from: added)["state"] == .string("ready"))
        #expect(agent.model.selected == selected && agent.model.shownFrame == nil)
        #expect(agent.model.maskEditor.selection == nil)
        let change = try #require(agent.state.changes.last)
        #expect(change.frames == [frame.url])
        #expect(change.revisions[frame.url]?.before == before.revision)
        #expect(change.revisions[frame.url]?.after == (try agent.reference()).revision)
        #expect(agent.manager.groupingLevel == 0)

        hand.model.selection = other.id
        hand.model.showFrame()
        await hand.model.prepareManualAdjustments(for: other)
        let stock = hand.model.stockIndex(for: other)
        hand.model.recordVisibleAutomatic(for: other, stock: stock, aim: hand.model.printAim(for: other),
                                          settings: hand.model.settings(for: other, stock: stock))
        hand.manager.beginUndoGrouping()
        let target = try #require(hand.model.beginDrawnShape(.linear(.init(full: .init(x: 0.5, y: 0.125),
            zero: .init(x: 0.5, y: 0.375))), tool: .linear, operation: nil, for: other))
        hand.model.setMaskValue(.exposure, to: 0.75, mask: target.mask, for: other)
        hand.model.setMaskAmount(1.5, mask: target.mask, for: other)
        hand.model.setMaskBalance(.warmth, to: 20, mask: target.mask, for: other)
        hand.model.endManualGesture(for: other)
        hand.manager.endUndoGrouping()
        try await hand.model.flushManualSaves()

        let (agentRecipe, handRecipe) = try (agent.savedRecipe(), hand.savedRecipe())
        let a = try #require(agentRecipe.manual?.adjustments.masks.masks.first)
        let b = try #require(handRecipe.manual?.adjustments.masks.masks.first)
        #expect(a.copy(id: b.id) == b)
        #expect(agentRecipe.manual?.maskNotes.names[a.id.uuidString] == handRecipe.manual?.maskNotes.names[b.id.uuidString])
        let reopened = try await BatchEditFixture.openModel(agent.fixture)
        #expect(reopened.masks(for: frame) == [a])
    }

    /// A mask keeps its Amount as a fraction, and dividing by 100 costs a Float its last digit.
    @Test func aMasksAmountComesBackAsItWasSet() async throws {
        let fixture = try await MaskFixture.open()
        defer { fixture.remove() }
        let made = try await fixture.call(.addMask, fixture.linear.merging(["amount": .number(8.9)]) { $1 })
        #expect(try fixture.record(from: made)["amount"] == .number(8.9))
        var mask = try #require(fixture.model.masks(for: fixture.frame).first)
        for tenths in 0...2000 {
            let set = Double(tenths) / 10
            mask.amount = Float(set) / 100
            let record = try agentTestObject(fixture.model.agentMaskRecord(mask, name: "Fixture", for: fixture.frame))
            #expect(record["amount"] == .number(set))
        }
    }

    @Test func maskWritesNameAnOutdatedBaseline() async throws {
        let fixture = try await MaskFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frame
        let made = try await fixture.call(.addMask, fixture.linear)
        let id = try fixture.maskID(made)
        model.stockDigests[model.stockIndex(for: frame)] = String(repeating: "b", count: 64)
        try #require(model.adjustmentIssue(for: frame) != nil)
        let reference = try fixture.reference()
        let before = model.manualEdits[frame.url]
        for (handler, arguments) in [
            (AgentToolHandler.addMask, fixture.linear),
            (.updateMask, ["mask_id": .string(id.uuidString), "name": .string("Fixture")]),
            (.deleteMask, ["mask_id": .string(id.uuidString)]),
        ] {
            let result = try await fixture.call(handler, arguments, reference: reference)
            #expect(result.code == .notReady)
            #expect(result.fields["reason"] == .string("baseline_outdated"))
            #expect(result.fields["reference"] == reference.value)
        }
        #expect(model.manualEdits[frame.url] == before)
    }

    @Test func batchWritesStillWaitForTheirSaveReceiptByDefault() async throws {
        let fixture = try await MaskFixture.open()
        defer { fixture.remove() }
        let result = try await fixture.call(.adjustFrames, [
            "references": .array([try fixture.reference().value]), "light": .object(["exposure": .number(0.25)]),
        ])
        guard case .array(let outcomes) = result.fields["outcomes"] else { throw AgentCode.internalError }
        let receipt = try agentTestObject(outcomes.first)
        #expect(receipt["save"] == .string("saved") && receipt["published"] == .bool(true))
        #expect(try fixture.savedRecipe().manual?.adjustments.exposureEV == 0.25)
    }

    @Test func radialPlacementUsesUprightAspectAndStaleLensReferenceIsRefused() async throws {
        let fixture = try await MaskFixture.open(portrait: true)
        defer { fixture.remove() }
        let added = try await fixture.call(.addMask, [
            "kind": .string("radial"), "center": .object(["x": .number(0.5), "y": .number(0.75)]),
            "semi_axis_a": .number(0.2), "semi_axis_b": .number(0.1), "angle_degrees": .integer(90), "feather": .integer(25),
        ])
        let mask = try #require(fixture.model.masks(for: fixture.frame).first)
        guard case .radial(let radial) = mask.components[0].shape else { Issue.record("Expected a radial gradient"); return }
        #expect(radial.center == MaskPoint(x: 0.25, y: 0.75))
        #expect(radial.semiAxisA == 0.2 && radial.semiAxisB == 0.1 && abs(radial.angle - .pi / 2) < 0.000_001 && radial.feather == 25)
        #expect(radial.geometry != nil)
        let old = try AgentFrameReference(#require(added.fields["reference"]))
        var edit = try #require(fixture.model.manualEdits[fixture.frame.url])
        edit.adjustments = edit.adjustments.settingLens(try LensSettings(arguments: "distortion-amount=150"))
        fixture.model.manualEdits[fixture.frame.url] = edit
        fixture.model.recordAgentFrameChange(for: fixture.frame)
        let refused = try await fixture.call(.updateMask,
            ["mask_id": .string(mask.id.uuidString), "name": .string("Stale")], reference: old)
        #expect(refused.code == .editChanged)
        #expect(fixture.model.maskName(mask.id, for: fixture.frame) == "Radial 1")
    }

    @Test(arguments: SmartKind.allCases)
    func smartKindsReturnPendingAndStoreTheirFill(kind: SmartKind) async throws {
        let fixture = try await MaskFixture.open()
        let engine = MaskFillStandIn()
        fixture.use(engine)
        defer { engine.release(); fixture.remove() }
        let added = try await fixture.call(.addMask, ["kind": .string(kind.rawValue)])
        #expect(added.fields["save"] == .string("saving") && added.fields["published"] == .null)
        let next = try agentTestString(added.fields["next"])
        #expect(next.contains("still making the mask") && next.contains("Call get_frame"))
        #expect(next.contains("Edit › Undo removes it now") && next.contains("the undo tool can take it back once it is filled"))
        let id = try fixture.maskID(added)
        #expect(try fixture.record(from: added)["state"] == .string("pending"))
        #expect(fixture.model.maskEditor.selection == nil)
        #expect(try await fixture.readState() == .string("pending"))
        let overlay = try await fixture.call(.viewFrame, ["reference": try fixture.reference().value,
                                                          "overlay_mask_id": .string(id.uuidString)])
        #expect(overlay.code == .maskPending && overlay.pictures.isEmpty)
        try await fixture.waitUntil { engine.started }
        engine.release()
        await fixture.fill(id)?.value
        #expect(try await fixture.readState() == .string("ready"))
        let saved = try #require(fixture.model.mask(id, for: fixture.frame))
        guard case .smart(let smart) = saved.components[0].shape else { Issue.record("Expected a smart selection"); return }
        #expect(smart.kind == kind)
        let raster = try #require(smart.raster)
        #expect(try fixture.model.maskSeedStore.load(raster) == engine.raster)
        try await fixture.model.flushManualSaves()
        #expect(try fixture.savedRecipe().manual?.adjustments.masks.rasters == [raster])
        fixture.manager.undo()
        #expect(fixture.model.masks(for: fixture.frame).isEmpty)
        #expect(!fixture.manager.canUndo)
        await fixture.model.manualSaveTasks[fixture.frame.url]?.value
    }

    @Test func savedUnfinishedMaskIsTheOnlyDevelopIssue() async throws {
        let fixture = try await MaskFixture.open()
        let engine = MaskFillStandIn()
        fixture.use(engine)
        defer { engine.release(); fixture.remove() }

        let added = try await fixture.call(.addMask, [
            "kind": .string("sky"), "light": .object(["exposure": .number(0.75)]),
        ])
        let id = try fixture.maskID(added), frame = fixture.frame, model = fixture.model
        try await model.flushManualSaves()
        #expect(try fixture.savedRecipe().manual?.adjustments.masks.masks.first?.pendingSmart == [.sky])
        await model.open(fixture.fixture.roll)
        await model.manualRestoreTask?.value
        _ = try #require(await model.settledDecision())
        #expect(model.smartMasks.run(.init(frame: frame.url, mask: id)) == nil)
        #expect(model.manualIssue(for: frame) == nil)
        #expect(model.manualSaveFailures[frame.url] == nil && !model.maskSeedUnsaved.contains(frame.url))
        #expect(model.measurementFailures[frame.url] == nil && model.unavailableStockReason(for: frame) == nil)
        #expect(try await fixture.readState() == .string("pending"))

        func hasIssue() async throws -> AgentValue? {
            let list = try await fixture.call(.listFrames, [:], stage: .two)
            guard case .array(let rows) = list.fields["frames"] else { throw AgentCode.internalError }
            let name = AgentValue.string(frame.name)
            return try rows.map(agentTestObject).first { $0["name"] == name }?["has_issue"]
        }
        #expect(try await hasIssue() == .bool(true))

        let off = try await fixture.call(.updateMask, ["mask_id": .string(id.uuidString), "enabled": .bool(false)])
        #expect(off.fields["outcome"] == .string("applied"))
        #expect(try await hasIssue() == .bool(false))
    }

    enum GradientUndoBase: CaseIterable, Sendable {
        case unedited, compatibleLegacy, incompatibleAfterTwoUndos
    }

    @Test(arguments: GradientUndoBase.allCases)
    func nativeUndoLeavesAPersonsGradientPressInProgress(base: GradientUndoBase) async throws {
        let fixture = try await MaskFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frame
        if base != .unedited {
            var light: AgentObject = ["exposure": .number(0.25)]
            if base == .incompatibleAfterTwoUndos { light["highlights"] = .number(30) }
            let adjusted = try await fixture.call(.adjustFrames, [
                "references": .array([try fixture.reference().value]), "light": .object(light),
            ])
            #expect(adjusted.code == nil)
            model.manualEdits[frame.url]?.curveVersion = ManualRenderSettings.exposedBaseVersion
            model.recordAgentFrameChange(for: frame)
            model.saveManualFrame(frame)
            try await model.flushManualSaves()
            #expect(try fixture.savedRecipe().manual?.curveVersion == ManualRenderSettings.exposedBaseVersion)
            if base == .incompatibleAfterTwoUndos {
                #expect(model.maskCompilerGate(for: frame) == .needsUpdate)
                let compatible = try await fixture.call(.adjustFrames, [
                    "references": .array([try fixture.reference().value]), "light": .object(["highlights": .number(0)]),
                ])
                #expect(compatible.code == nil)
            }
        }
        let added = try await fixture.call(.addMask, fixture.linear)
        let agentMask = try fixture.maskID(added)
        model.selection = frame.id
        model.showFrame()

        let editor = model.maskEditor
        let canvas = MaskCanvasView(editor: editor)
        let geometry = FrameGeometry(area: CGSize(width: 600, height: 300),
            picture: CGRect(x: 0, y: 0, width: 600, height: 300), displayScale: 1)
        editor.canvas = canvas
        canvas.geometry = { geometry }
        editor.arm(.linear)
        func event(_ phase: MaskCanvasEvent.Phase, at point: CGPoint) {
            editor.canvasEvent(.init(phase: phase, fractions: geometry.normalized(point), point: point,
                                     modifiers: [], clickCount: 1))
        }
        event(.press, at: CGPoint(x: 100, y: 80))
        event(.drag, at: CGPoint(x: 250, y: 160))
        let draft = try #require(editor.press?.target?.mask)
        #expect(model.mask(agentMask, for: frame) != nil)

        fixture.manager.undo()

        #expect(editor.press?.target?.mask == draft && editor.selection?.mask == draft)
        #expect(model.manualGestures[frame.url] != nil)
        #expect(model.masks(for: frame).map(\.id) == [draft])
        #expect(model.manualEdits[frame.url]?.curveVersion == ManualRenderSettings.currentVersion)
        await model.manualSaveTasks[frame.url]?.value
        let committed = AgentReferences.committedEdit(for: frame, in: model)
        if base != .unedited {
            #expect(committed?.curveVersion == ManualRenderSettings.exposedBaseVersion)
            #expect(try fixture.savedRecipe().manual?.adjustments.masks.isEmpty == true)
        } else {
            #expect(committed == nil)
            #expect(try fixture.savedRecipe().manual == nil)
        }

        if base == .incompatibleAfterTwoUndos {
            fixture.manager.undo()
            #expect(editor.press?.target?.mask == draft && model.manualGestures[frame.url] != nil)
            #expect(model.maskCompilerGate(for: frame) == .needsUpdate)
        }

        fixture.manager.beginUndoGrouping()
        event(.release, at: CGPoint(x: 350, y: 200))
        fixture.manager.endUndoGrouping()
        try await model.flushManualSaves()
        #expect(editor.press == nil && model.manualGestures[frame.url] == nil)
        let saved = try #require(fixture.savedRecipe().manual)
        if base == .incompatibleAfterTwoUndos {
            #expect(saved.curveVersion == ManualRenderSettings.exposedBaseVersion)
            #expect(saved.adjustments.exposureEV == 0.25 && saved.adjustments.highlights == 30)
            #expect(saved.adjustments.masks.isEmpty && editor.tool == nil)
        } else {
            #expect(saved.adjustments.masks.masks.map(\.id) == [draft])
            #expect(saved.curveVersion == ManualRenderSettings.currentVersion)
        }
    }

    @Test func sharedAdmissionRefusesMaskCallsWhileRestoring() async throws {
        let fixture = try await MaskFixture.open()
        defer { fixture.remove() }
        let model = fixture.model
        let container = try agentTestContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let service = AgentService(container: container)
        service.start(for: model)
        try service.setEnabled(true)
        let connection = service.state.connect(hostName: "Mask restoration fixture")
        _ = await service.dispatch(AgentCall(tool: "status"), from: connection, stage: .three)
        let opening = try #require(service.state.openingID)
        try #require(service.allow(connection, opening: opening, changeEdits: true, seePreviews: false))
        _ = try fixture.reference()
        let reference = try #require(service.state.references.reference(for: fixture.frame, in: model))
        let arguments = fixture.linear.merging(["reference": reference.value]) { _, supplied in supplied }
        model.isRestoringManual = true

        let reply = await service.dispatch(AgentCall(tool: "add_mask", arguments: arguments),
                                           from: connection, stage: .three)

        #expect(reply?.code == .notReady)
        #expect(model.masks(for: fixture.frame).isEmpty && !fixture.manager.canUndo)
        model.isRestoringManual = false
        await service.stop()
    }

    @Test func smartFillWaitsForThePersonsGesture() async throws {
        let fixture = try await MaskFixture.open()
        let engine = MaskFillStandIn()
        fixture.use(engine)
        defer { engine.release(); fixture.remove() }
        let added = try await fixture.call(.addMask, ["kind": .string("sky")])
        let id = try fixture.maskID(added)
        try await fixture.waitUntil { engine.started }
        let fill = try #require(fixture.fill(id))
        fixture.model.beginManualGesture(for: fixture.frame)
        engine.release()
        try await fixture.waitUntil { fixture.model.maskSeedStore.contains(engine.raster.identity) }
        #expect(try await fixture.readState() == .string("pending"))
        #expect(fixture.model.manualGestures[fixture.frame.url] != nil)
        fixture.model.endManualGesture(for: fixture.frame)
        await fill.value
        #expect(try await fixture.readState() == .string("ready"))
        await fixture.model.manualSaveTasks[fixture.frame.url]?.value
    }

    @Test(arguments: [false, true], [false, true])
    func pendingSkyFillFollowsItsFrameWhenAnotherFrameMoves(placedByAgent: Bool, movesMaskedFrame: Bool) async throws {
        let fixture = try await MaskFixture.open()
        let engine = MaskFillStandIn()
        fixture.use(engine)
        defer { engine.release(); fixture.remove() }
        let model = fixture.model, frame = fixture.frame
        let roll = try #require(model.roll)
        let moving = try #require(movesMaskedFrame ? frame : roll.frames.first { $0.url != frame.url })
        let id: UUID
        if placedByAgent {
            let added = try await fixture.call(.addMask, ["kind": .string("sky")])
            id = try fixture.maskID(added)
        } else {
            model.selection = frame.id
            model.showFrame()
            await model.prepareManualAdjustments(for: frame)
            let stock = model.stockIndex(for: frame)
            model.recordVisibleAutomatic(for: frame, stock: stock, aim: model.printAim(for: frame),
                                         settings: model.settings(for: frame, stock: stock))
            model.manualReadySources[frame.url] = try SourceDigests.shared.digest(of: frame.url)
            fixture.manager.beginUndoGrouping()
            model.addSmartMask(.sky, for: frame)
            fixture.manager.endUndoGrouping()
            id = try #require(model.masks(for: frame).first?.id)
            model.closeFrame()
        }
        try await fixture.waitUntil { engine.started }
        let fill = try #require(fixture.fill(id))
        try #require(model.mask(id, for: frame)?.pendingSmart == [.sky])

        let destination = fixture.fixture.root.appendingPathComponent("Destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let rollID = try #require(model.bookmarks.addRoll(destination, name: "Destination", origin: .inPlace)).id
        let opening = model.manualGeneration
        try #require(model.canChangeFrames([moving]))
        model.moveFrames([moving], toRoll: rollID)
        let move = try #require(model.frameMoveTask)
        await move.value
        let newLocation = destination.appendingPathComponent(moving.url.lastPathComponent)
        try #require(FileManager.default.fileExists(atPath: newLocation.path))
        #expect(model.manualGeneration == opening)
        #expect(model.roll?.frames.count == roll.frames.count - 1)

        engine.release()
        await fill.value
        try await model.flushManualSaves()
        let savedRaw = movesMaskedFrame ? newLocation : frame.url
        let recipe = try Recipe.decodeStrict(Data(contentsOf: RecipeStore.besideRaw(savedRaw)))
        let savedMasks = try #require(recipe.manual?.adjustments.masks)
        let saved = try #require(savedMasks.masks.first { $0.id == id })
        if movesMaskedFrame {
            #expect(model.roll?.frames.contains { $0.url == frame.url } == false)
            #expect(model.mask(id, for: frame) == nil && model.smartMasks.arrived[id] == nil)
            #expect(saved.pendingSmart == [.sky] && savedMasks.rasters.isEmpty)
            #expect(!model.maskSeedStore.contains(engine.raster.identity))
        } else {
            let retained = try #require(model.roll?.frames.first { $0.url == frame.url })
            #expect(model.mask(id, for: retained)?.pendingSmart.isEmpty == true)
            #expect(saved.pendingSmart.isEmpty)
            #expect(savedMasks.rasters.map(\.id) == [engine.raster.identity])
            #expect(model.maskSeedStore.contains(engine.raster.identity))
        }
        #expect(model.smartMasks.run(.init(frame: frame.url, mask: id)) == nil)
    }

    @Test func maskRefusalNamesSettingsWhenItOpensDuringPreparation() async throws {
        let fixture = try await MaskFixture.open()
        let engine = MaskFillStandIn()
        fixture.use(engine)
        defer { engine.release(); fixture.remove() }
        let model = fixture.model
        _ = try fixture.reference()
        let container = try agentTestContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let service = AgentService(container: container)
        service.start(for: model)
        try service.setEnabled(true)
        let connection = service.state.connect(hostName: "Mask preparation fixture")
        _ = await service.dispatch(AgentCall(tool: "status"), from: connection, stage: .three)
        let opening = try #require(service.state.openingID)
        try #require(service.allow(connection, opening: opening, changeEdits: true, seePreviews: false))
        let reference = try #require(service.state.references.reference(for: fixture.frame, in: model))
        let request = AgentCall(tool: "add_mask", arguments: ["reference": reference.value, "kind": .string("person")])
        var checks = 0
        let observed = AgentToolHandler("add_mask") { call, context in
            let wrapped = AgentToolContext(model: model, state: context.state, connectionID: context.connectionID,
                openingID: context.openingID, stage: context.stage, deadline: context.deadline,
                checkAccess: { access throws(AgentCode) in
                    if case .edits = access {
                        checks += 1
                        if checks == 2 { model.showWorkspacePage(.settings) }
                    }
                    try context.checkAccess(access)
                }, reportProgress: context.reportProgress, setReplyRelease: context.setReplyRelease)
            return try await AgentToolHandler.addMask.run(call, wrapped)
        }
        let result = await service.dispatch(request, from: connection, stage: .three, handler: observed)
        #expect(checks == 2 && model.workspacePage == .settings)
        #expect(result?.code == .appBusy && result?.fields["busy"] == .string("settings"))
        #expect(result?.fields["next"] == .string("Argent is showing Settings. Wait for the person to return to the roll, then try again."))
        #expect(result?.fields["reference"] == reference.value)
        #expect(model.masks(for: fixture.frame).isEmpty && !fixture.manager.canUndo)
        await service.stop()
    }

    @Test func undoBeforeTheFillDiscardsItAndRestoresThePin() async throws {
        let fixture = try await MaskFixture.open()
        let engine = MaskFillStandIn()
        fixture.use(engine)
        defer { engine.release(); fixture.remove() }
        let added = try await fixture.call(.addMask, ["kind": .string("sky")])
        let id = try fixture.maskID(added)
        try await fixture.waitUntil { engine.started }
        let fill = try #require(fixture.fill(id))
        fixture.manager.undo()
        engine.release()
        await fill.value
        #expect(fixture.model.manualEdits[fixture.frame.url] == nil)
        #expect(fixture.model.smartMasks.arrived[id] == nil)
        #expect(fixture.model.maskEditor.selection == nil && fixture.model.shownFrame == nil)
        try await fixture.model.flushManualSaves()
        #expect(try fixture.savedRecipe().manual == nil)
    }

    @Test func agentUndoBeforeFillReturnsAndDiscardsTheLateResult() async throws {
        let fixture = try await MaskFixture.open()
        let engine = MaskFillStandIn()
        fixture.use(engine)
        defer { engine.release(); fixture.remove() }
        let added = try await fixture.call(.addMask, ["kind": .string("sky")])
        let id = try fixture.maskID(added), step = try #require(added.fields["step_id"])
        try await fixture.waitUntil { engine.started }
        let fill = try #require(fixture.fill(id))

        let undone = try await fixture.call(.undo, ["step_id": step])
        #expect(undone.fields["outcome"] == .string("applied"))
        #expect(fixture.model.masks(for: fixture.frame).isEmpty)
        engine.release()
        await fill.value
        #expect(fixture.model.masks(for: fixture.frame).isEmpty)
        try await fixture.model.flushManualSaves()
        #expect(try fixture.savedRecipe().manual == nil)
    }

    @Test func completedFillExtendsItsStepAndSurvivesNativeUndoAndRedo() async throws {
        let fixture = try await MaskFixture.open()
        let engine = MaskFillStandIn()
        fixture.use(engine)
        defer { engine.release(); fixture.remove() }
        let added = try await fixture.call(.addMask, ["kind": .string("sky")])
        let id = try fixture.maskID(added), stepID = try #require(added.fields["step_id"])
        let url = fixture.frame.url
        let pending = try #require(fixture.state.changes.last?.revisions[url])
        try await fixture.waitUntil { engine.started }
        let fill = try #require(fixture.fill(id))
        engine.release()
        await fill.value
        let completed = try #require(fixture.state.changes.last?.revisions[url])
        #expect(completed.before == pending.before && completed.after != pending.after)
        #expect(try fixture.reference().revision == completed.after)
        #expect(try await fixture.readState() == .string("ready"))
        let raster = try #require(fixture.model.manualAdjustments(for: fixture.frame).masks.rasters.first)

        fixture.manager.undo()
        #expect(fixture.model.masks(for: fixture.frame).isEmpty)
        fixture.manager.redo()
        #expect(fixture.model.manualAdjustments(for: fixture.frame).masks.rasters.first == raster)

        let undone = try await fixture.call(.undo, ["step_id": stepID])
        #expect(undone.fields["outcome"] == .string("applied"))
        #expect(fixture.model.masks(for: fixture.frame).isEmpty)
        fixture.manager.undo()
        #expect(fixture.model.manualAdjustments(for: fixture.frame).masks.rasters.first == raster)
        fixture.manager.redo()
        #expect(fixture.model.masks(for: fixture.frame).isEmpty)
        try await fixture.model.flushManualSaves()
    }

    @Test func restartedSkyFillAfterNativeRedoKeepsAgentUndoAvailable() async throws {
        let fixture = try await MaskFixture.open()
        let restarted = MaskFillStandIn()
        defer { restarted.release(); fixture.remove() }
        let (id, step) = try await fixture.redoPendingSky(using: restarted)
        #expect(try await fixture.readState() == .string("pending"))
        #expect((try? AgentUndoHistory.agentEditsPlan(in: fixture.model, state: fixture.state, stage: .three)) != nil)

        let fill = try #require(fixture.fill(id))
        restarted.release()
        await fill.value
        try #require(try await fixture.readState() == .string("ready"))
        #expect((try? AgentUndoHistory.agentEditsPlan(in: fixture.model, state: fixture.state, stage: .three)) != nil)
        let undone = try await fixture.call(.undo, ["step_id": step])
        #expect(undone.code == nil)
        #expect(undone.fields["outcome"] == .string("applied"))
        #expect(fixture.model.masks(for: fixture.frame).isEmpty)
        try await fixture.model.flushManualSaves()
    }

    @Test func retriedSkyFillKeepsAgentUndoAvailable() async throws {
        let fixture = try await MaskFixture.open()
        let retried = MaskFillStandIn()
        let failed = MaskFillStandIn(state: "failed", next: retried)
        fixture.use(failed)
        defer { failed.release(); retried.release(); fixture.remove() }
        _ = try await fixture.call(.status, [:])
        let added = try await fixture.call(.addMask, ["kind": .string("sky")])
        let id = try fixture.maskID(added), step = try #require(added.fields["step_id"])
        try await fixture.waitUntil { failed.started }
        let first = try #require(fixture.fill(id))
        failed.release()
        await first.value
        try #require(try await fixture.readState() == .string("failed"))
        #expect((try? AgentUndoHistory.agentEditsPlan(in: fixture.model, state: fixture.state, stage: .three)) != nil)

        fixture.model.retrySelection(id, for: fixture.frame)
        try await fixture.waitUntil { retried.started }
        let fill = try #require(fixture.fill(id))
        retried.release()
        await fill.value
        try #require(try await fixture.readState() == .string("ready"))
        #expect((try? AgentUndoHistory.agentEditsPlan(in: fixture.model, state: fixture.state, stage: .three)) != nil)
        let undone = try await fixture.call(.undo, ["step_id": step])
        #expect(undone.code == nil)
        #expect(undone.fields["outcome"] == .string("applied"))
        #expect(fixture.model.masks(for: fixture.frame).isEmpty)
        try await fixture.model.flushManualSaves()
    }

    @Test func restartedSkyFillAfterAHandEditLeavesAgentUndoStale() async throws {
        let fixture = try await MaskFixture.open()
        let restarted = MaskFillStandIn()
        defer { restarted.release(); fixture.remove() }
        let (id, step) = try await fixture.redoPendingSky(using: restarted)
        let model = fixture.model, frame = fixture.frame
        let redone = try #require(fixture.state.changes.last?.revisions[frame.url]?.after)
        #expect(try fixture.reference().revision == redone)

        let fill = try #require(fixture.fill(id))
        fixture.manager.beginUndoGrouping()
        model.beginManualGesture(for: frame)
        _ = model.setManualAdjustments(try model.manualAdjustments(for: frame).setting(.exposure, to: -0.5), for: frame)
        model.endManualGesture(for: frame)
        fixture.manager.endUndoGrouping()
        let handRevision = try #require(fixture.reference().revision)
        #expect(handRevision != redone)
        restarted.release()
        await fill.value

        #expect(try await fixture.readState() == .string("ready"))
        #expect(try fixture.reference().revision != handRevision)
        #expect(model.manualAdjustments(for: frame).exposureEV == -0.5)
        #expect(fixture.state.changes.last?.revisions[frame.url]?.after == redone)
        #expect(try await fixture.call(.undo, ["step_id": step]).code == .undoUnavailable)
        try await model.flushManualSaves()
    }

    @Test func restartedSkyFillAfterAnAgentEditLeavesBothStepsStale() async throws {
        let fixture = try await MaskFixture.open()
        let restarted = MaskFillStandIn()
        defer { restarted.release(); fixture.remove() }
        let (id, step) = try await fixture.redoPendingSky(using: restarted)
        let url = fixture.frame.url
        let placement = try #require(fixture.state.changes.last?.revisions[url]?.after)
        let fill = try #require(fixture.fill(id))
        let adjusted = try await fixture.call(.adjustFrames, [
            "references": .array([try fixture.reference().value]), "light": .object(["exposure": .number(-0.5)]),
        ])
        let adjustment = try #require(adjusted.fields["step_id"])
        let beforeFill = try #require(fixture.state.changes.last?.revisions[url]?.after)
        #expect(beforeFill != placement)
        #expect(try fixture.reference().revision == beforeFill)

        restarted.release()
        await fill.value
        #expect(try await fixture.readState() == .string("ready"))
        #expect(try fixture.reference().revision != beforeFill)
        #expect(fixture.state.changes.map { $0.revisions[url]?.after } == [placement, beforeFill])
        for id in [step, adjustment] {
            #expect(try await fixture.call(.undo, ["step_id": id]).code == .undoUnavailable)
        }
        try await checkNativeHistoryAfterACompletedFill(in: fixture)
    }

    @Test func nativeUndoWithoutRedoDropsTheLateSkyFillAndKeepsTheOldReceipt() async throws {
        let fixture = try await MaskFixture.open()
        let engine = MaskFillStandIn()
        fixture.use(engine)
        defer { engine.release(); fixture.remove() }
        let added = try await fixture.call(.addMask, ["kind": .string("sky")])
        let id = try fixture.maskID(added), step = try #require(added.fields["step_id"])
        try await fixture.waitUntil { engine.started }
        let fill = try #require(fixture.fill(id))
        let url = fixture.frame.url
        let pending = try #require(fixture.state.changes.last?.revisions[url]?.after)

        fixture.manager.undo()
        let undone = try #require(fixture.reference().revision)
        engine.release()
        await fill.value

        #expect(fixture.model.masks(for: fixture.frame).isEmpty)
        #expect(fixture.model.smartMasks.arrived[id] == nil)
        #expect(try fixture.reference().revision == undone && undone != pending)
        #expect(fixture.state.changes.last?.revisions[url]?.after == pending)
        #expect(try await fixture.call(.undo, ["step_id": step]).code == .undoUnavailable)
        try await fixture.model.flushManualSaves()
        #expect(try fixture.savedRecipe().manual == nil)
    }

    @Test func completedFillAfterAnAgentAdjustmentKeepsTheNativeHistory() async throws {
        let fixture = try await MaskFixture.open()
        let engine = MaskFillStandIn()
        fixture.use(engine)
        defer { engine.release(); fixture.remove() }
        let added = try await fixture.call(.addMask, ["kind": .string("sky")])
        let id = try fixture.maskID(added), maskStep = try #require(added.fields["step_id"])
        try await fixture.waitUntil { engine.started }
        let fill = try #require(fixture.fill(id))
        let adjusted = try await fixture.call(.adjustFrames, [
            "references": .array([try fixture.reference().value]), "light": .object(["exposure": .number(-0.5)]),
        ])
        let adjustment = try #require(adjusted.fields["step_id"])
        #expect(adjustment != maskStep)
        #expect(try await fixture.readState() == .string("pending"))
        let beforeFill = try #require(fixture.state.changes.last?.revisions[fixture.frame.url]?.after)
        #expect(try fixture.reference().revision == beforeFill)
        engine.release()
        await fill.value
        #expect(try await fixture.readState() == .string("ready"))
        #expect(try fixture.reference().revision != beforeFill)

        for step in [maskStep, adjustment] {
            let refused = try await fixture.call(.undo, ["step_id": step])
            #expect(refused.code == .undoUnavailable)
        }
        #expect(fixture.model.manualAdjustments(for: fixture.frame).exposureEV == -0.5)
        try await checkNativeHistoryAfterACompletedFill(in: fixture)
    }

    @Test(arguments: [false, true])
    func nativeHistoryWithAHandEditMatchesHandPlacement(placedByAgent: Bool) async throws {
        let fixture = try await MaskFixture.open()
        let engine = MaskFillStandIn()
        fixture.use(engine)
        defer { engine.release(); fixture.remove() }
        let model = fixture.model, frame = fixture.frame
        model.selection = frame.id
        model.showFrame()
        await model.prepareManualAdjustments(for: frame)
        let stock = model.stockIndex(for: frame)
        model.recordVisibleAutomatic(for: frame, stock: stock, aim: model.printAim(for: frame),
                                     settings: model.settings(for: frame, stock: stock))
        let step: AgentValue?
        if placedByAgent {
            let added = try await fixture.call(.addMask, ["kind": .string("sky")])
            step = try #require(added.fields["step_id"])
        } else {
            fixture.manager.groupsByEvent = false
            fixture.manager.beginUndoGrouping()
            model.addSmartMask(.sky, for: frame)
            fixture.manager.endUndoGrouping()
            step = nil
        }
        let id = try #require(model.masks(for: frame).first?.id)
        try await fixture.waitUntil { engine.started }
        let fill = try #require(fixture.fill(id))
        fixture.manager.beginUndoGrouping()
        model.beginManualGesture(for: frame)
        _ = model.setManualAdjustments(try model.manualAdjustments(for: frame).setting(.exposure, to: -0.5), for: frame)
        model.endManualGesture(for: frame)
        fixture.manager.endUndoGrouping()

        let recorded = fixture.state.changes.last?.revisions[frame.url]?.after
        #expect(try await fixture.readState() == .string("pending"))
        if let step {
            let beforeFill = try await fixture.call(.undo, ["step_id": step])
            #expect(beforeFill.code == .undoUnavailable)
        }
        engine.release()
        await fill.value
        #expect(try await fixture.readState() == .string("ready"))
        #expect(model.manualAdjustments(for: frame).exposureEV == -0.5)
        if let step {
            #expect(fixture.state.changes.last?.revisions[frame.url]?.after == recorded)
            let afterFill = try await fixture.call(.undo, ["step_id": step])
            #expect(afterFill.code == .undoUnavailable)
        }

        try await checkNativeHistoryAfterACompletedFill(in: fixture)
    }

    private func checkNativeHistoryAfterACompletedFill(in fixture: MaskFixture) async throws {
        let model = fixture.model, frame = fixture.frame
        fixture.manager.undo()
        #expect(try await fixture.readState() == .string("ready"))
        #expect(model.manualAdjustments(for: frame).exposureEV == 0)
        fixture.manager.undo()
        #expect(model.masks(for: frame).isEmpty)
        fixture.manager.redo()
        #expect(try await fixture.readState() == .string("ready"))
        #expect(model.manualAdjustments(for: frame).exposureEV == 0)
        fixture.manager.redo()
        #expect(try await fixture.readState() == .string("ready"))
        #expect(model.manualAdjustments(for: frame).exposureEV == -0.5)
        try await model.flushManualSaves()
    }

    @Test func rawReplacementDiscardsTheOldFill() async throws {
        let fixture = try await MaskFixture.open()
        let engine = MaskFillStandIn()
        fixture.use(engine)
        defer { engine.release(); fixture.remove() }
        let added = try await fixture.call(.addMask, ["kind": .string("sky")])
        let id = try fixture.maskID(added)
        try await fixture.waitUntil { engine.started }
        let fill = try #require(fixture.fill(id))
        let raw = fixture.frame.url
        var bytes = try Data(contentsOf: raw)
        bytes.append(0)
        try bytes.write(to: raw, options: .atomic)
        engine.release()
        await fill.value
        #expect(fixture.model.smartMasks.arrived[id] == nil)
        #expect(fixture.model.mask(id, for: fixture.frame)?.pendingSmart == [.sky])
        #expect(try await fixture.readState() == .string("failed"))
        await fixture.model.manualSaveTasks[raw]?.value
    }

    @Test func aNewRollOpeningDiscardsTheOldFill() async throws {
        let fixture = try await MaskFixture.open()
        let engine = MaskFillStandIn()
        fixture.use(engine)
        defer { engine.release(); fixture.remove() }
        let added = try await fixture.call(.addMask, ["kind": .string("sky")])
        let id = try fixture.maskID(added)
        try await fixture.waitUntil { engine.started }
        let fill = try #require(fixture.fill(id))
        let opening = try fixture.reference().openingID
        await fixture.model.open(fixture.fixture.duplicateNamesRoll)
        engine.release()
        await fill.value
        #expect(fixture.state.references.synchronize(with: fixture.model) != opening)
        #expect(fixture.model.smartMasks.arrived[id] == nil)
        #expect(fixture.model.roll?.frames.allSatisfy { fixture.model.masks(for: $0).isEmpty } == true)
    }

    @Test(arguments: ["empty", "failed"])
    func unsuccessfulSmartFillsRemainReadable(state: String) async throws {
        let fixture = try await MaskFixture.open()
        let engine = MaskFillStandIn(state: state)
        fixture.use(engine)
        defer { engine.release(); fixture.remove() }
        let added = try await fixture.call(.addMask, ["kind": .string("person")])
        let id = try fixture.maskID(added)
        try await fixture.waitUntil { engine.started }
        engine.release()
        await fixture.fill(id)?.value
        #expect(try await fixture.readState() == .string(state))
        #expect(fixture.model.mask(id, for: fixture.frame) != nil)
        await fixture.model.manualSaveTasks[fixture.frame.url]?.value
    }

    @Test func missingModelsDoNotPlaceAMaskOrOpenSettingsAndStatusNamesVision() async throws {
        let fixture = try await MaskFixture.open()
        fixture.use(MaskFillStandIn(availability: [.sky: .needsModels("pack missing"), .subject: .needsModels("pack missing"),
                                                    .background: .needsModels("pack missing"), .person: .available]))
        defer { fixture.remove() }
        let result = try await fixture.call(.addMask, ["kind": .string("subject")])
        #expect(result.code == .modelsMissing)
        #expect(try agentTestString(result.fields["next"]).contains("Settings › Mask models"))
        #expect(fixture.model.masks(for: fixture.frame).isEmpty && !fixture.manager.canUndo)
        #expect(!fixture.model.maskModels.isShown && !fixture.model.maskModels.isRunning)
        let status = try await fixture.call(.status, [:])
        let kinds = try agentTestObject(status.fields["smart_masks"])
        #expect(kinds == ["sky": .string("models_missing"), "person": .string("available"),
                          "subject": .string("models_missing"), "background": .string("models_missing")])
        let stageTwo = try await fixture.call(.status, [:], stage: .two)
        #expect(stageTwo.fields["smart_masks"] == nil)
    }

    @Test func updateAndDeleteEachHaveOneUndoAndKeepCompareToAuto() async throws {
        let fixture = try await MaskFixture.open()
        defer { fixture.remove() }
        fixture.model.selection = fixture.frame.id
        fixture.model.showFrame()
        fixture.model.isComparingAuto = true
        let start = try fixture.reference()
        let added = try await fixture.call(.addMask, fixture.linear, reference: start)
        let id = try fixture.maskID(added)
        #expect(fixture.model.isComparingAuto)
        #expect(fixture.model.maskEditor.selection == nil)
        let repeated = try await fixture.call(.addMask, fixture.linear, reference: start)
        #expect(repeated.code == .editChanged && fixture.model.masks(for: fixture.frame).count == 1)
        let patch: [(String, AgentValue, String)] = [
            ("name", .string("Hills"), "Agent: Rename Mask"), ("invert", .bool(true), "Agent: Invert Mask"),
            ("enabled", .bool(false), "Agent: Turn Mask Off"),
        ]
        for (key, value, title) in patch {
            let result = try await fixture.call(.updateMask, ["mask_id": .string(id.uuidString), key: value])
            #expect(result.fields["outcome"] == .string("applied"))
            #expect(fixture.manager.undoActionName == title)
            #expect(fixture.manager.groupingLevel == 0 && fixture.model.isComparingAuto)
            let same = try await fixture.call(.updateMask, ["mask_id": .string(id.uuidString), key: value])
            #expect(same.fields["outcome"] == .string("unchanged") && same.fields["step_id"] == nil)
        }
        let deleted = try await fixture.call(.deleteMask, ["mask_id": .string(id.uuidString)])
        #expect(deleted.fields["save"] == .string("saved"))
        #expect(fixture.model.masks(for: fixture.frame).isEmpty)
        #expect(fixture.manager.undoActionName == "Agent: Delete Mask")
        fixture.manager.undo()
        #expect(fixture.model.mask(id, for: fixture.frame)?.isEnabled == false)
        fixture.manager.undo()
        #expect(fixture.model.mask(id, for: fixture.frame)?.isEnabled == true)
        fixture.manager.undo()
        #expect(fixture.model.mask(id, for: fixture.frame)?.components[0].invert == false)
        fixture.manager.undo()
        #expect(fixture.model.maskName(id, for: fixture.frame) == "Linear 1")
        fixture.manager.undo()
        #expect(!fixture.manager.canUndo && fixture.model.masks(for: fixture.frame).isEmpty)
        #expect(fixture.model.shownFrame == fixture.frame)
        await fixture.model.manualSaveTasks[fixture.frame.url]?.value
    }

    @Test func seventeenthMaskIsRefusedAndRenamingACompoundMaskKeepsItsComponents() async throws {
        let fixture = try await MaskFixture.open()
        defer { fixture.remove() }
        _ = try await fixture.call(.addMask, fixture.linear)
        var edit = try #require(fixture.model.manualEdits[fixture.frame.url])
        var compound = try #require(edit.adjustments.masks.masks.first)
        compound.components.append(.init(operation: .subtract, shape: .radial(.init(center: .init(x: 0.5, y: 0.4),
            semiAxisA: 0.2, semiAxisB: 0.1))))
        let masks = [compound] + (1..<MaskSet.maximumMasks).map { _ in compound.copy() }
        edit.adjustments = try edit.adjustments.settingMasks(MaskSet(masks: masks))
        fixture.model.manualEdits[fixture.frame.url] = edit
        fixture.model.recordAgentFrameChange(for: fixture.frame)
        let refused = try await fixture.call(.addMask, fixture.linear)
        #expect(refused.code == .maskLimit)
        let renamed = try await fixture.call(.updateMask, ["mask_id": .string(compound.id.uuidString), "name": .string("Compound")])
        let info = try fixture.record(from: renamed)
        #expect(info["name"] == .string("Compound"))
        let invert = try await fixture.call(.updateMask, ["mask_id": .string(compound.id.uuidString), "invert": .bool(true)])
        #expect(invert.code == .invalidArguments)
        #expect(fixture.model.masks(for: fixture.frame) == masks)
        #expect(try fixture.savedRecipe().manual?.adjustments.masks.masks == masks)
        let stageTwo = try await fixture.call(.getFrame, ["reference": try fixture.reference().value], stage: .two)
        let stageThree = try await fixture.call(.getFrame, ["reference": try fixture.reference().value])
        guard case .array(let two) = stageTwo.fields["masks"], case .array(let three) = stageThree.fields["masks"] else {
            Issue.record("Expected mask lists at both stages"); return
        }
        #expect(try agentTestObject(two.first)["components"] == nil)
        #expect(try agentTestObject(three.first)["components"] == info["components"])
    }
}

@MainActor
private final class MaskFixture {
    let fixture: AgentFixtureRoll
    let model: RollModel
    let frame: Frame
    let state = AgentState()
    let manager = UndoManager()
    let connection = UUID()

    private init(_ fixture: AgentFixtureRoll, model: RollModel, frame: Frame) {
        self.fixture = fixture
        self.model = model
        self.frame = frame
        model.manualUndoManager = manager
    }

    static func open(portrait: Bool = false) async throws -> MaskFixture {
        let fixture = try AgentFixtureRoll.make()
        do {
            let raw = fixture.roll.resolvingSymlinksInPath().appendingPathComponent("DSC00001.ARW")
            try Self.header(portrait: portrait).write(to: raw)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -5)], ofItemAtPath: raw.path)
            _ = try ARWFrameInfo.read(from: raw)
            _ = try ARWLayout.read(from: raw)
            let model = try await BatchEditFixture.openModel(fixture)
            let frame = try #require(model.roll?.frames.first { $0.url.lastPathComponent == raw.lastPathComponent })
            return MaskFixture(fixture, model: model, frame: frame)
        } catch {
            try? fixture.remove()
            throw error
        }
    }

    func remove() {
        model.analysisTask?.cancel()
        model.clearManualSession()
        try? fixture.remove()
    }

    func reference() throws -> AgentFrameReference {
        if model.manualReadySources[frame.url] == nil {
            model.manualReadySources[frame.url] = try SourceDigests.shared.digest(of: frame.url)
        }
        let reference = try #require(state.references.reference(for: frame, in: model))
        try #require(reference.revision != nil)
        return reference
    }

    var linear: AgentObject { [
        "kind": .string("linear"), "full": .object(["x": .number(0.5), "y": .number(0.25)]),
        "zero": .object(["x": .number(0.5), "y": .number(0.75)]),
    ] }

    func call(_ handler: AgentToolHandler, _ arguments: AgentObject, reference: AgentFrameReference? = nil,
              stage: AgentStage = .three) async throws -> AgentToolResult {
        var input = arguments
        if ["add_mask", "update_mask", "delete_mask"].contains(handler.name) {
            input["reference"] = try (reference ?? self.reference()).value
        }
        let opening = try #require(state.references.synchronize(with: model))
        if handler.name == "status", state.connections[connection] == nil {
            state.openingID = opening
            state.connect(hostName: "Mask fixture", id: connection)
            _ = try? state.admit(connection, opening: opening)
            _ = state.allow(connection, opening: opening, changeEdits: true, seePreviews: false)
        }
        let context = AgentToolContext(model: model, state: state, connectionID: connection, openingID: opening,
            stage: stage, deadline: .now + .seconds(4), checkAccess: { _ in }, reportProgress: { _, _ in })
        let result = try await handler.run(AgentCall(tool: handler.name, arguments: input), context)
        let descriptor = try #require(AgentCatalogue.tools(at: stage).first { $0.name == handler.name })
        let projected = AgentResultBuilder.build(result, for: descriptor, stage: stage)
        if result.code == nil {
            #expect(projected.code == nil)
            #expect(MCPValidation.validatesToolOutput(result.fields, against: descriptor.outputSchema.json(at: stage)))
        }
        return projected
    }

    func record(from result: AgentToolResult) throws -> AgentObject { try agentTestObject(result.fields["mask"]) }

    func maskID(_ result: AgentToolResult) throws -> UUID {
        try #require(UUID(uuidString: agentTestString(result.fields["mask_id"])))
    }

    func readState() async throws -> AgentValue? {
        let reference = try #require(state.references.reference(for: frame, in: model))
        let result = try await call(.getFrame, ["reference": reference.value])
        guard case .array(let masks) = result.fields["masks"] else { throw AgentCode.internalError }
        return try agentTestObject(masks.first)["state"]
    }

    func savedRecipe() throws -> Recipe {
        try Recipe.decodeStrict(Data(contentsOf: RecipeStore.besideRaw(frame.url)))
    }

    func use(_ engine: MaskFillStandIn) {
        model.smartMasks.inference = MaskInference(engine: engine, turns: DecodeTurns())
    }

    func redoPendingSky(using restarted: MaskFillStandIn) async throws -> (UUID, AgentValue) {
        let initial = MaskFillStandIn(next: restarted)
        use(initial)
        defer { initial.release() }
        _ = try await call(.status, [:])
        let added = try await call(.addMask, ["kind": .string("sky")])
        let id = try maskID(added), step = try #require(added.fields["step_id"])
        try await waitUntil { initial.started }
        let first = try #require(fill(id))

        manager.undo()
        try #require(model.masks(for: frame).isEmpty)
        initial.release()
        await first.value
        manager.redo()
        try await waitUntil { restarted.started }
        return (id, step)
    }

    func fill(_ id: UUID) -> Task<Void, Never>? { model.smartMasks.fills[.init(frame: frame.url, mask: id)]?.task }

    func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition())
    }

    private static func header(portrait: Bool) -> Data {
        func u16(_ n: Int) -> [UInt8] { [UInt8(n & 255), UInt8(n >> 8 & 255)] }
        func u32(_ n: Int) -> [UInt8] { (0..<4).map { UInt8(n >> (8 * $0) & 255) } }
        func short(_ tag: Int, _ n: Int) -> [UInt8] { u16(tag) + u16(3) + u32(1) + u16(n) + u16(0) }
        func long(_ tag: Int, _ n: Int) -> [UInt8] { u16(tag) + u16(4) + u32(1) + u32(n) }
        var bytes = [0x49, 0x49] + u16(42) + u32(8)
        bytes += u16(2) + short(0x0112, portrait ? 6 : 1) + long(0x014A, 38) + u32(0)
        bytes += u16(4) + long(0x0100, 1200) + long(0x0101, 600)
        bytes += short(0x0103, 1) + short(0x0106, 32803) + u32(0)
        return Data(bytes)
    }
}

private final class MaskFillStandIn: SmartMaskEngine {
    private let gate = AsyncStream<Void>.makeStream()
    private let began = OSAllocatedUnfairLock(initialState: false)
    private let available: [SmartKind: SmartAvailability]
    private let state: String
    private let next: MaskFillStandIn?
    let raster = try! MaskRaster(width: 16, height: 16, plane: Array(repeating: 127, count: 256))
    var pins: SmartModelPins { SmartModelPins() }
    var started: Bool { began.withLock { $0 } }

    init(state: String = "ready", availability: [SmartKind: SmartAvailability] = [:], next: MaskFillStandIn? = nil) {
        self.state = state
        available = availability
        self.next = next
    }

    func availability(of kind: SmartKind) -> SmartAvailability { available[kind] ?? .available }
    func release() { gate.continuation.finish() }

    func picture(of frame: Frame, lens: LensSettings, stopped: @escaping @Sendable () -> Bool) async -> SmartPictureHandle? {
        SmartPictureHandle(frame: frame.url, content: 0)
    }

    func find(_ kind: SmartKind, on picture: SmartPictureHandle, frame: Frame, sourceSHA256: String,
              stage: @escaping @Sendable (SmartStage) -> Void) async throws -> (SmartResult, MaskFrame) {
        let first = began.withLock { started in
            let first = !started
            started = true
            return first
        }
        if !first, let next {
            return try await next.find(kind, on: picture, frame: frame, sourceSHA256: sourceSHA256, stage: stage)
        }
        for await _ in gate.stream {}
        if state == "failed" { throw CocoaError(.fileReadCorruptFile) }
        let shape = try MaskFrame(orientation: 1, width: 1200, height: 600, decoder: .raw9, lensCorrection: false)
        let provenance = RasterProvenance(engine: "test", engineRevision: "1", parameters: [:], operatingSystem: "test", app: "test",
            input: .init(kind: "neutral-print", width: 1200, height: 600, colorSpace: "sRGB", sourceSHA256: sourceSHA256),
            created: Date(timeIntervalSince1970: 0))
        if state == "empty" { return (.nothingFound(kind, provenance), shape) }
        return (.seed(SmartSeed(kind: kind, raster: raster, provenance: provenance)), shape)
    }

    func unloadSky() async -> Bool { false }
    func releasePictures() {}
}

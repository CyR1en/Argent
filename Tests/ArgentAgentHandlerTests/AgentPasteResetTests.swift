import AppKit
import ArgentAgent
@testable import ArgentApp
import ArgentCore
import ArgentRoll
import Foundation
import Testing

@MainActor @Suite(.serialized)
struct AgentPasteResetTests {
    @Test func pasteAllClearsAbsentPartsAndOnlyLeavesThem() async throws {
        let fixture = try await BatchEditFixture.openForPasteReset()
        defer { fixture.remove() }
        let source = fixture.frames[0], all = fixture.frames[1], only = fixture.frames[2]
        let curves: AgentValue = .object(["tone": .object(["regions": .object(["darks": .integer(12)])])])
        _ = try await fixture.adjust([fixture.pasteResetReference(all), fixture.pasteResetReference(only)], [
            "light": .object(["contrast": .integer(10)]),
            "presence": .object(["clarity": .integer(12)]), "curves": curves,
        ])
        _ = try await fixture.adjust([fixture.pasteResetReference(source)], ["light": .object(["exposure": .number(0.75)])])
        fixture.model.adjustmentsClipboard = fixture.model.clipboard(of: all)
        let clipboard = fixture.model.adjustmentsClipboard
        let selection = fixture.model.selected
        let onlyBefore = try #require(fixture.model.manualEdits[only.url])
        let sourceArgument = try self.source(source, in: fixture)
        let allResult = try await fixture.paste(sourceArgument, to: [all])
        let onlyResult = try await fixture.paste(sourceArgument, to: [only], only: ["light", "curves"])
        #expect(try fixture.pasteResetOutcomes(allResult, "paste_adjustments").first?["outcome"] == .string("applied"))
        #expect(try fixture.pasteResetOutcomes(onlyResult, "paste_adjustments").first?["outcome"] == .string("applied"))
        let copied = fixture.model.manualAdjustments(for: all), partial = fixture.model.manualAdjustments(for: only)
        #expect(copied.exposureEV == 0.75 && copied.contrast == 0 && copied.curves.isIdentity && copied.presence.isIdentity)
        #expect(partial.exposureEV == 0.75 && partial.contrast == 0 && partial.curves == onlyBefore.adjustments.curves)
        #expect(partial.presence == onlyBefore.adjustments.presence)
        #expect(fixture.model.manualEdits[only.url]?.baseline == onlyBefore.baseline)
        #expect(fixture.model.adjustmentsClipboard == clipboard && fixture.model.selected == selection)
        try await fixture.model.flushManualSaves()
        let reopened = try await BatchEditFixture.openModel(fixture.fixture)
        #expect(reopened.manualAdjustments(for: all) == copied)
        #expect(reopened.manualAdjustments(for: only) == partial)
    }

    @Test func pasteNamesTheSourceFramesOutdatedBaseline() async throws {
        let fixture = try await BatchEditFixture.openForPasteReset()
        defer { fixture.remove() }
        let model = fixture.model, source = fixture.frames[0], target = fixture.frames[1]
        _ = try await fixture.adjust([fixture.pasteResetReference(source)], ["light": .object(["exposure": .integer(1)])])
        model.stockDigests[model.stockIndex(for: source)] = String(repeating: "b", count: 64)
        try #require(model.adjustmentIssue(for: source) != nil)
        let reference = try fixture.pasteResetReference(source)
        let raw = try await fixture.paste(self.source(source, in: fixture), to: [target])
        let descriptor = try #require(AgentCatalogue.tools(at: .two).first { $0.name == "paste_adjustments" })
        let result = AgentResultBuilder.build(raw, for: descriptor, stage: .two)
        #expect(result.code == .notReady)
        #expect(result.fields["reason"] == .string("baseline_outdated"))
        #expect(result.fields["reference"] == reference.value)
        #expect(model.manualEdits[target.url] == nil)
    }

    @Test func pasteKeepsCompareToAutoOnTheShownFrame() async throws {
        let fixture = try await BatchEditFixture.openForPasteReset()
        defer { fixture.remove() }
        let source = fixture.frames[0], target = fixture.frames[1]
        _ = try await fixture.adjust([fixture.pasteResetReference(source)], ["light": .object(["exposure": .number(0.5)])])
        try await fixture.openInspector(on: target)
        fixture.manager.beginUndoGrouping()
        #expect(fixture.model.setManualAdjustments(try ManualAdjustments(exposureEV: 0.25), for: target))
        fixture.manager.endUndoGrouping()
        fixture.model.isComparingAuto = true
        let result = try await fixture.paste(self.source(source, in: fixture), to: [target])
        #expect(try fixture.pasteResetOutcomes(result, "paste_adjustments").first?["outcome"] == .string("applied"))
        #expect(fixture.model.isComparingAuto && fixture.model.shownFrame == target)
        fixture.manager.undo()
        #expect(fixture.model.isComparingAuto && fixture.model.shownFrame == target)
        #expect(fixture.model.manualAdjustments(for: target).exposureEV == 0.25)
    }

    @Test func savedPresetPartsApplyToSixFramesInOneUndoStep() async throws {
        let fixture = try await BatchEditFixture.openForPasteReset()
        defer { fixture.remove() }
        let frames = Array(fixture.frames.prefix(6))
        let preset = UserPreset(name: "Fixture preset", includedParts: [.light, .curves],
                                adjustments: try ManualAdjustments(exposureEV: 0.5))
        try fixture.model.presetStore.save(preset)
        fixture.model.reloadLookPresets()
        _ = try await fixture.adjust(frames.map(fixture.pasteResetReference), [
            "presence": .object(["clarity": .integer(22)]),
            "curves": .object(["tone": .object(["regions": .object(["darks": .integer(12)])])]),
        ])
        let before = frames.map { fixture.model.manualEdits[$0.url] }
        let references = try frames.map(fixture.pasteResetReference)
        fixture.manager.removeAllActions()
        let listed = try await fixture.call(.listPresets, arguments: [:])
        let entry = try #require(listed.fields["presets"]?.pasteResetArray?.first?.pasteResetObject)
        let id = try #require(entry["id"]), revision = try #require(entry["revision"])
        let result = try await fixture.paste(.object(["preset": .object(["id": id, "revision": revision])]), to: frames)
        let outcomes = try fixture.pasteResetOutcomes(result, "paste_adjustments")
        #expect(outcomes.count == 6)
        #expect(outcomes.allSatisfy { $0["outcome"] == .string("applied") && $0["save"] == .string("saved") })
        #expect(fixture.manager.undoActionName == "Agent: Paste Adjustments to 6 Frames")
        #expect(fixture.manager.groupsByEvent && fixture.manager.groupingLevel == 0)
        let change = try #require(fixture.state.changes.last)
        #expect(result.fields["step_id"] == .string(change.id.uuidString))
        for (frame, reference) in zip(frames, references) {
            let values = fixture.model.manualAdjustments(for: frame)
            #expect(values.exposureEV == 0.5 && values.curves.isIdentity && values.presence.clarity == 22)
            #expect(change.revisions[frame.url]?.before == reference.revision)
            #expect(change.revisions[frame.url]?.after == (try fixture.pasteResetReference(frame)).revision)
        }
        let selection = fixture.model.selected
        fixture.manager.undo()
        #expect(frames.map { fixture.model.manualEdits[$0.url] } == before)
        #expect(!fixture.manager.canUndo && fixture.model.selected == selection && fixture.model.shownFrame == nil)
        try await fixture.model.flushManualSaves()
        let reopened = try await BatchEditFixture.openModel(fixture.fixture)
        #expect(frames.map { reopened.manualEdits[$0.url] } == before)
    }

    @Test func presetOnlyAppliesTheNamedSavedParts() async throws {
        let fixture = try await BatchEditFixture.openForPasteReset()
        defer { fixture.remove() }
        let target = fixture.frames[0]
        let preset = UserPreset(name: "Fixture preset", includedParts: [.light, .filmControls],
            ratedAt: .oneStopOver, grain: .off, adjustments: try ManualAdjustments(exposureEV: 0.5))
        fixture.model.lookPresets = [preset]
        let initial = fixture.model.manualAdjustments(for: target)
        let result = try await fixture.paste(presetSource(preset), to: [target], only: ["film_controls", "presence"])
        #expect(try fixture.pasteResetOutcomes(result, "paste_adjustments").first?["outcome"] == .string("applied"))
        #expect(fixture.model.manualAdjustments(for: target) == initial)
        let own = fixture.model.frameControls(target)
        #expect(own.ratedAt == .oneStopOver && own.grain == .off && own.stock == nil)
    }

    @Test func lightAndBalanceAreTwoPartsOfAFrameAsInPasteOnlyAndOneOfAPreset() async throws {
        let fixture = try await BatchEditFixture.openForPasteReset()
        defer { fixture.remove() }
        let model = fixture.model, source = fixture.frames[0]
        let targets = Array(fixture.frames[1...3]), byHand = fixture.frames[4]
        _ = try await fixture.adjust([fixture.pasteResetReference(source)], [
            "light": .object(["exposure": .number(0.75)]), "balance": .object(["warmth": .integer(12)]),
        ])
        _ = try await fixture.adjust((targets + [byHand]).map(fixture.pasteResetReference), [
            "light": .object(["contrast": .integer(10)]), "balance": .object(["warmth": .integer(-5)]),
        ])
        let sourceArgument = try self.source(source, in: fixture)
        _ = try await fixture.paste(sourceArgument, to: [targets[0]], only: ["light"])
        let light = model.manualAdjustments(for: targets[0])
        #expect(light.exposureEV == 0.75 && light.contrast == 0 && light.balance == PrintBalance(warmth: -5))
        _ = try #require(await model.paste(model.clipboard(of: source), parts: .light, to: [byHand], batch: false)?.value)
        #expect(model.manualAdjustments(for: byHand) == light)

        _ = try await fixture.paste(sourceArgument, to: [targets[1]], only: ["balance"])
        let balance = model.manualAdjustments(for: targets[1])
        #expect(balance.exposureEV == 0 && balance.contrast == 10 && balance.balance == PrintBalance(warmth: 12))

        let preset = UserPreset(name: "Fixture preset", includedParts: [.light],
                                adjustments: model.manualAdjustments(for: source))
        model.lookPresets = [preset]
        _ = try await fixture.paste(presetSource(preset), to: [targets[2]], only: ["light"])
        #expect(model.manualAdjustments(for: targets[2]) == model.manualAdjustments(for: source))
        let refused = try await fixture.paste(presetSource(preset), to: [targets[2]], only: ["balance"])
        #expect(refused.code == .invalidArguments && refused.fields["field"] == .string("parts"))
    }

    @Test func presetOnlyUsesTheStocksItsChosenPartsNeed() async throws {
        let fixture = try await BatchEditFixture.openForPasteReset()
        defer { fixture.remove() }
        let target = fixture.frames[0]
        let preset = UserPreset(name: "Missing stock", includedParts: [.light, .stock], baseStockID: "fixture-missing-stock",
                                adjustments: try ManualAdjustments(exposureEV: 0.75))
        fixture.model.lookPresets = [preset]
        let source = try presetSource(preset)
        let all = try await fixture.paste(source, to: [target])
        #expect(all.code == .stockMissing)
        let only = try await fixture.paste(source, to: [target], only: ["light"])
        #expect(try fixture.pasteResetOutcomes(only, "paste_adjustments").first?["outcome"] == .string("applied"))
        #expect(fixture.model.manualAdjustments(for: target).exposureEV == 0.75)
        #expect(fixture.model.frameControls(target).stock == nil)
    }

    @Test func pasteOnlyEveryPartKeepsTheMatchingPin() async throws {
        let fixture = try await BatchEditFixture.openForPasteReset()
        defer { fixture.remove() }
        let source = fixture.frames[0], target = fixture.frames[1], whole = fixture.frames[2]
        _ = try await fixture.adjust([fixture.pasteResetReference(target), fixture.pasteResetReference(whole)], [
            "light": .object(["exposure": .number(0.25)]),
        ])
        let halation = fixture.model.output.halation == 25 ? 50 : 25
        _ = try await fixture.adjust([fixture.pasteResetReference(source)], [
            "light": .object(["exposure": .number(0.75)]), "presence": .object(["clarity": .integer(15)]),
            "curves": .object(["tone": .object(["regions": .object(["darks": .integer(12)])])]),
            "lens": .object(["vignetting": .object(["amount": .integer(10)])]),
            "geometry": .object(["straighten": .number(2.5)]), "balance": .object(["warmth": .integer(8)]),
            "look": .object(["rated_at": .integer(1), "halation": .integer(Int64(halation))]),
        ])
        var edit = try #require(fixture.model.manualEdits[source.url])
        let mask = Mask(components: [MaskComponent(shape: .linear(.init(full: .init(x: 0, y: 0), zero: .init(x: 1, y: 1))))])
        edit.adjustments = edit.adjustments.settingMasks(try MaskSet(masks: [mask]))
        fixture.model.manualEdits[source.url] = edit
        fixture.model.recordAgentFrameChange(for: source)
        try #require(fixture.model.clipboard(of: source).parts == .all)
        let pin = try #require(fixture.model.manualEdits[target.url]?.baseline)
        let sourceArgument = try self.source(source, in: fixture)
        let only = try await fixture.paste(sourceArgument, to: [target], only: [
            "light", "balance", "presence", "curves", "masks", "lens", "frame_controls", "film", "geometry",
        ])
        #expect(try fixture.pasteResetOutcomes(only, "paste_adjustments").first?["outcome"] == .string("applied"))
        #expect(fixture.model.manualEdits[target.url]?.baseline == pin)
        #expect(fixture.model.frameControls(target).ratedAt == .oneStopOver)
        #expect(fixture.model.manualAdjustments(for: target).geometry.straighten == 2.5)
        #expect(fixture.model.manualAdjustments(for: target).balance.warmth == 8)
        let all = try await fixture.paste(sourceArgument, to: [whole])
        #expect(try fixture.pasteResetOutcomes(all, "paste_adjustments").first?["outcome"] == .string("applied"))
        #expect(fixture.model.manualEdits[whole.url]?.baseline.controls.ratedAt == .oneStopOver)
        #expect(fixture.model.manualAdjustments(for: whole).geometry.straighten == 2.5)
    }

    @Test func maskOnlyPasteNamesTheDestinationCompilerUpdate() async throws {
        let fixture = try await BatchEditFixture.openForPasteReset()
        defer { fixture.remove() }
        let model = fixture.model, source = fixture.frames[0], target = fixture.frames[1]
        _ = try await fixture.adjust([fixture.pasteResetReference(source), fixture.pasteResetReference(target)], [
            "light": .object(["exposure": .number(0.5), "highlights": .integer(20)]),
        ])
        var sourceEdit = try #require(model.manualEdits[source.url])
        let shape = MaskComponent(shape: .linear(.init(full: .init(x: 0, y: 0), zero: .init(x: 1, y: 1))))
        sourceEdit.adjustments = sourceEdit.adjustments.settingMasks(try MaskSet(masks: [Mask(components: [shape])]))
        model.manualEdits[source.url] = sourceEdit
        model.recordAgentFrameChange(for: source)
        var older = try #require(model.manualEdits[target.url])
        older.curveVersion = ManualRenderSettings.exposedBaseVersion
        model.manualEdits[target.url] = older
        model.recordAgentFrameChange(for: target)
        try #require(model.adjustmentIssue(for: target) == nil && model.maskCompilerGate(for: target) == .needsUpdate)
        let reference = try fixture.pasteResetReference(target)
        let steps = fixture.state.changes.count
        let clipboard = model.clipboard(of: source)
        let masks = try await model.pastedMasks(of: clipboard)
        let native = model.pasted(clipboard, carried: .masks, masks: masks, autoAims: [:], isWholePaste: false, on: target)
        guard case .failure(let refusal) = native else {
            Issue.record("An older Light compiler unexpectedly accepted Masks Only")
            return
        }
        #expect(refusal.why == "Its adjustments were made with an earlier version of Argent. Update Automatic Baseline to add masks to it.")

        let reply = try await fixture.paste(self.source(source, in: fixture), to: [target], only: ["masks"])
        let row = try #require(fixture.pasteResetOutcomes(reply, "paste_adjustments").first)
        #expect(row["code"] == .string("not_ready"))
        #expect(row["reason"] == .string("baseline_update_needed"))
        #expect(row["reference"] == reference.value)
        #expect(row["next"] == .string("Ask the person to follow the warning in Light or Masks for this frame, then read this frame again."))
        #expect(model.manualEdits[target.url] == older && fixture.state.changes.count == steps)
    }

    @Test func pasteOnlyRefusesToReturnAPinToItsUpdatedStock() async throws {
        try await checkPasteWithUpdatedStock(.filmOnly)
    }

    @Test func presetPasteRefusesToReturnAPinToItsUpdatedStock() async throws {
        try await checkPasteWithUpdatedStock(.preset)
    }

    @Test func pasteAllRepinsToTheUpdatedStock() async throws {
        try await checkPasteWithUpdatedStock(.all)
    }

    private enum StockPaste {
        case filmOnly, preset, all
    }

    private func checkPasteWithUpdatedStock(_ route: StockPaste) async throws {
        let fixture = try await BatchEditFixture.openForPasteReset()
        defer { fixture.remove() }
        let model = fixture.model
        let source = fixture.frames[0], target = fixture.frames[1]
        let destinations = [fixture.frames[2], target, fixture.frames[3]]
        let base = model.installedStocks
        let stockIndex = base.count, stockID = "pin-test"
        func installStock(midGray: Float) {
            let updated = Stock(id: stockID, displayName: "Pin Test", status: "synthetic", boxSpeed: 200,
                                densityRange: 2.5, negative: LUT3D.identity(size: 2, encoding: LogEncoding(midGray: midGray)),
                                print: LUT3D.identity(size: 2), origin: .userImported, hasSpec: true)
            let stocks = base + [updated]
            model.films?.reloadStocks(stocks)
            model.stockDigests = stocks.map(\.digest)
            model.stockVersion += 1
        }
        installStock(midGray: 0.18)
        model.setStock(stockIndex, for: target)
        _ = try await fixture.adjust(destinations.map(fixture.pasteResetReference), [
            "light": .object(["exposure": .number(0.25)]),
        ])
        let obsoleteEdit = try #require(model.manualEdits[target.url])
        try #require(obsoleteEdit.baseline.stockID == stockID)
        model.setStock(nil, for: target)
        model.saveManualFrame(target)
        try await model.flushManualSaves()
        installStock(midGray: 0.2)
        let stockDigest = model.stockDigests[stockIndex]
        try #require(stockDigest != obsoleteEdit.baseline.stockDigest)
        model.setStock(stockIndex, for: source)
        _ = try await fixture.adjust([fixture.pasteResetReference(source)], [
            "light": .object(["exposure": .number(0.75)]),
        ])
        try await model.flushManualSaves()
        try #require(model.adjustmentIssue(for: target) == nil)
        let references = try destinations.map(fixture.pasteResetReference)
        let edits = destinations.map { model.manualEdits[$0.url] }
        let controls = destinations.map { model.frameControls($0) }
        let recipeURL = RecipeStore.besideRaw(target.url)
        let recipe = try Data(contentsOf: recipeURL)
        try #require(try Recipe.decodeStrict(recipe).manual == obsoleteEdit)
        fixture.manager.removeAllActions()

        let result: AgentToolResult
        switch route {
        case .filmOnly:
            result = try await fixture.paste(self.source(source, in: fixture), references: references, only: ["film"])
        case .preset:
            let preset = UserPreset(name: "Updated stock preset", includedParts: [.light, .stock], baseStockID: stockID,
                                    adjustments: try ManualAdjustments(exposureEV: 0.75))
            try model.presetStore.save(preset)
            model.reloadLookPresets()
            result = try await fixture.paste(presetSource(preset), references: references)
        case .all:
            result = try await fixture.paste(self.source(source, in: fixture), references: references)
        }
        let outcomes = try fixture.pasteResetOutcomes(result, "paste_adjustments")
        try #require(outcomes.count == destinations.count)
        let appliedFrames = route == .all ? destinations : destinations.filter { $0 != target }
        for (index, frame) in destinations.enumerated() {
            let outcome = outcomes[index]
            if frame == target && route != .all {
                #expect(outcome["outcome"] == .string("skipped") && outcome["code"] == .string("not_ready"))
                #expect(try fixture.pasteResetReference(frame) == references[index])
                #expect(model.manualEdits[frame.url] == edits[index] && model.frameControls(frame) == controls[index])
                #expect(try Data(contentsOf: recipeURL) == recipe)
            } else {
                #expect(outcome["outcome"] == .string("applied") && outcome["save"] == .string("saved"))
                #expect(try fixture.pasteResetReference(frame) != references[index])
                let edit = try #require(model.manualEdits[frame.url])
                #expect(edit.adjustments.exposureEV == (route == .filmOnly ? 0.25 : 0.75))
                #expect(edit.baseline.stockDigest == (route == .all ? stockDigest : edits[index]?.baseline.stockDigest))
                #expect(model.frameControls(frame).stock == stockID && model.adjustmentIssue(for: frame) == nil)
                let saved = try Recipe.decodeStrict(Data(contentsOf: RecipeStore.besideRaw(frame.url)))
                #expect(saved.manual == edit && saved.frame.stock == stockID)
            }
        }
        let change = try #require(fixture.state.changes.last)
        #expect(result.fields["step_id"] == .string(change.id.uuidString))
        #expect(change.frames == appliedFrames.map(\.url))
        #expect(fixture.manager.undoActionName == "Agent: Paste Adjustments to \(appliedFrames.count) Frames")
        fixture.manager.undo()
        try await model.flushManualSaves()
        #expect(!fixture.manager.canUndo)
        #expect(destinations.map { model.manualEdits[$0.url] } == edits)
        #expect(destinations.map { model.frameControls($0) } == controls)
    }

    @Test func undoOfAnOriginalPasteResumesTheHeldSliderOnAuto() async throws {
        let fixture = try await BatchEditFixture.openForPasteReset()
        defer { fixture.remove() }
        let source = fixture.frames[0], target = fixture.frames[1]
        _ = try await fixture.reset([source], mode: "original")
        let sourceArgument = try self.source(source, in: fixture)
        let pasted = try await fixture.paste(sourceArgument, to: [target], only: ["light"])
        #expect(try fixture.pasteResetOutcomes(pasted, "paste_adjustments").first?["outcome"] == .string("applied"))
        try #require(fixture.model.manualEdits[target.url]?.baseline.origin == .original)
        try await fixture.openInspector(on: target)
        fixture.model.beginLightAdjusting(for: target)
        fixture.model.moveLight(.light(.contrast), to: 20, for: target)
        fixture.manager.undo()
        #expect(fixture.model.lightAdjusting == target.url)
        fixture.manager.beginUndoGrouping()
        fixture.model.endLightAdjusting(for: target)
        fixture.manager.endUndoGrouping()
        try await fixture.model.flushManualSaves()
        let reopened = try await BatchEditFixture.openModel(fixture.fixture)
        #expect(reopened.manualEdits[target.url]?.baseline.origin == .auto)
        #expect(reopened.manualAdjustments(for: target).contrast == 20)
    }

    @Test func pasteRefusesStaleMissingAndSelfSources() async throws {
        let fixture = try await BatchEditFixture.openForPasteReset()
        defer { fixture.remove() }
        let source = fixture.frames[0], target = fixture.frames[1]
        let old = try self.source(source, in: fixture)
        _ = try await fixture.adjust([fixture.pasteResetReference(source)], ["light": .object(["exposure": .number(0.5)])])
        let stale = try await fixture.paste(old, to: [target])
        #expect(stale.code == .editChanged && stale.fields["reference"] == old.pasteResetObject?["frame"])
        let fresh = try self.source(source, in: fixture)
        let selfPaste = try await fixture.paste(fresh, to: [target, source])
        #expect(selfPaste.code == .invalidArguments)
        let preset = UserPreset(name: "Missing stock", includedParts: [.stock], baseStockID: "fixture-missing-stock")
        fixture.model.lookPresets = [preset]
        let presetArgument = try presetSource(preset)
        let missingStock = try await fixture.paste(presetArgument, to: [target])
        #expect(missingStock.code == .stockMissing && missingStock.fields["field"] == .string("source"))
        fixture.model.lookPresets = []
        let missingPreset = try await fixture.paste(presetArgument, to: [target])
        #expect(missingPreset.code == .presetMissing)
        #expect(fixture.model.manualEdits[target.url] == nil && fixture.state.changes.count == 1)
    }

    @Test func pasteChecksFrameSourceAgainAfterPreparation() async throws {
        let fixture = try await BatchEditFixture.openForPasteReset()
        defer { fixture.remove() }
        let source = fixture.frames[0], target = fixture.frames[1]
        _ = try await fixture.adjust([fixture.pasteResetReference(source)], ["light": .object(["exposure": .number(0.5)])])
        let old = try self.source(source, in: fixture)
        let hold = try await pauseMeasurement(of: target, in: fixture)
        let reference = try fixture.pasteResetReference(target)
        let call = Task { try await fixture.paste(old, references: [reference]) }
        defer {
            hold.release()
            call.cancel()
        }
        try await waitForPreparation(hold, of: target)
        var replacement = try #require(fixture.model.manualEdits[source.url])
        replacement.adjustments = try ManualAdjustments(exposureEV: 1)
        fixture.model.manualEdits[source.url] = replacement
        fixture.model.recordAgentFrameChange(for: source)
        hold.release()
        let result = try await call.value
        #expect(result.code == .editChanged)
        #expect(fixture.model.manualEdits[target.url] == nil && fixture.state.changes.count == 1)
    }

    @Test func cancellingPasteDuringPreparationLeavesTheTargetUntouched() async throws {
        let fixture = try await BatchEditFixture.openForPasteReset()
        defer { fixture.remove() }
        let target = fixture.frames[0]
        let preset = UserPreset(name: "Fixture preset", includedParts: [.light],
                                adjustments: try ManualAdjustments(exposureEV: 0.5))
        fixture.model.lookPresets = [preset]
        let source = try presetSource(preset)
        let hold = try await pauseMeasurement(of: target, in: fixture)
        let reference = try fixture.pasteResetReference(target)
        var admitted = false
        let call = Task {
            try await fixture.call(.pasteAdjustments, arguments: [
                "source": source, "references": .array([reference.value]), "mode": .string("all"),
            ], checkAccess: { _ in admitted = true })
        }
        defer {
            hold.release()
            call.cancel()
        }
        try await waitForPreparation(hold, of: target)
        let admissionDeadline = ContinuousClock.now + .seconds(2)
        while !admitted && ContinuousClock.now < admissionDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(admitted)
        call.cancel()
        await #expect(throws: CancellationError.self) { try await call.value }
        #expect(fixture.model.manualEdits[target.url] == nil)
        #expect(fixture.state.changes.isEmpty && !fixture.manager.canUndo)
        #expect(try fixture.pasteResetReference(target) == reference)
    }

    @Test func pasteChecksPresetAgainAfterPreparation() async throws {
        let fixture = try await BatchEditFixture.openForPasteReset()
        defer { fixture.remove() }
        let target = fixture.frames[0]
        let preset = UserPreset(name: "Fixture preset", includedParts: [.light],
                                adjustments: try ManualAdjustments(exposureEV: 0.5))
        fixture.model.lookPresets = [preset]
        let source = try presetSource(preset)
        let hold = try await pauseMeasurement(of: target, in: fixture)
        let reference = try fixture.pasteResetReference(target)
        let call = Task { try await fixture.paste(source, references: [reference]) }
        defer {
            hold.release()
            call.cancel()
        }
        try await waitForPreparation(hold, of: target)
        fixture.model.lookPresets = [UserPreset(id: preset.id, name: "Replaced preset", includedParts: [.light],
                                               adjustments: try ManualAdjustments(exposureEV: 1))]
        hold.release()
        #expect(try await call.value.code == .presetChanged)
        #expect(fixture.model.manualEdits[target.url] == nil && fixture.state.changes.isEmpty)
    }

    @Test func pasteChecksPresetStockAgainAfterPreparation() async throws {
        let fixture = try await BatchEditFixture.openForPasteReset()
        defer { fixture.remove() }
        let target = fixture.frames[0]
        let stock = try #require(fixture.model.currentStock)
        let preset = UserPreset(name: "Fixture preset", includedParts: [.light, .stock], baseStockID: stock.id,
                                adjustments: try ManualAdjustments(exposureEV: 0.5))
        fixture.model.lookPresets = [preset]
        let source = try presetSource(preset)
        let hold = try await pauseMeasurement(of: target, in: fixture)
        let reference = try fixture.pasteResetReference(target)
        let call = Task { try await fixture.paste(source, references: [reference]) }
        defer {
            hold.release()
            call.cancel()
        }
        try await waitForPreparation(hold, of: target)
        fixture.model.stockDigests[fixture.model.stockIndex] = String(repeating: "b", count: 64)
        hold.release()
        #expect(try await call.value.code == .stockChanged)
        #expect(fixture.model.manualEdits[target.url] == nil && fixture.state.changes.isEmpty)
    }

    @Test func pasteReportsPendingSkyWithTheDestinationsMaskID() async throws {
        let fixture = try await BatchEditFixture.openForPasteReset()
        defer { fixture.remove() }
        let source = fixture.frames[0], target = fixture.frames[1]
        _ = try await fixture.adjust([fixture.pasteResetReference(source)], ["light": .object(["exposure": .number(0.5)])])
        var edit = try #require(fixture.model.manualEdits[source.url])
        let mask = Mask(components: [MaskComponent(shape: .smart(SmartSelection(kind: .sky)))])
        edit.adjustments = edit.adjustments.settingMasks(try MaskSet(masks: [mask]))
        fixture.model.manualEdits[source.url] = edit
        fixture.model.recordAgentFrameChange(for: source)
        let result = try await fixture.paste(self.source(source, in: fixture), to: [target], only: ["masks"])
        let destination = try #require(fixture.model.masks(for: target).first)
        let pending = try fixture.pasteResetOutcomes(result, "paste_adjustments").first?["pending_masks"]?.pasteResetArray
        #expect(destination.id != mask.id && destination.pendingSmart == [.sky])
        #expect(pending == [.object([
            "id": .string(destination.id.uuidString), "kind": .string("sky"), "state": .string("pending"),
        ])])
    }

    @Test func resetAutoOriginalAndSameAsRollKeepTheirOwnRules() async throws {
        let fixture = try await BatchEditFixture.openForPasteReset()
        defer { fixture.remove() }
        let target = fixture.frames[0]
        _ = try await fixture.adjust([fixture.pasteResetReference(target)], [
            "light": .object(["exposure": .number(0.75)]),
            "look": .object(["rated_at": .integer(1), "grain": .string("off"), "halation": .integer(25)]),
        ])
        let own = fixture.model.frameControls(target)
        let original = try await fixture.reset([target], mode: "original")
        let originalEdit = try #require(fixture.model.manualEdits[target.url])
        #expect(try fixture.pasteResetOutcomes(original, "reset_frames").first?["outcome"] == .string("applied"))
        #expect(originalEdit.baseline.origin == .original && originalEdit.baseline.aim == PrintAim())
        #expect(originalEdit.adjustments.isIdentity && fixture.model.frameControls(target) == own)
        let again = try await fixture.reset([target], mode: "original")
        #expect(try fixture.pasteResetOutcomes(again, "reset_frames").first?["outcome"] == .string("unchanged"))
        #expect(again.fields["step_id"] == nil)
        let same = try await fixture.reset([target], mode: "same_as_roll")
        #expect(try fixture.pasteResetOutcomes(same, "reset_frames").first?["outcome"] == .string("applied"))
        #expect(fixture.model.frameControls(target).isEmpty && fixture.model.manualEdits[target.url] == originalEdit)
        fixture.manager.undo()
        #expect(fixture.model.frameControls(target) == own && fixture.model.manualEdits[target.url] == originalEdit)
        let auto = try await fixture.reset([target], mode: "current_auto")
        #expect(try fixture.pasteResetOutcomes(auto, "reset_frames").first?["outcome"] == .string("applied"))
        #expect(fixture.model.manualEdits[target.url] == nil && fixture.model.frameControls(target) == own)
    }

    @Test func currentAutoDiscardsTheUnrenderablePinThatOtherBatchEditsRefuse() async throws {
        let fixture = try await BatchEditFixture.openForPasteReset()
        defer { fixture.remove() }
        let target = fixture.frames[0]
        _ = try await fixture.adjust([fixture.pasteResetReference(target)], ["light": .object(["exposure": .number(0.75)])])
        fixture.model.stockDigests[fixture.model.stockIndex(for: target)] = String(repeating: "b", count: 64)
        try #require(fixture.model.adjustmentIssue(for: target) != nil)
        let adjustment = try await fixture.adjust([fixture.pasteResetReference(target)], ["light": .object(["exposure": .integer(2)])])
        #expect(try fixture.outcomes(adjustment).first?["code"] == .string("not_ready"))
        #expect(fixture.model.manualAdjustments(for: target).exposureEV == 0.75)
        let original = try await fixture.reset([target], mode: "original")
        #expect(try fixture.pasteResetOutcomes(original, "reset_frames").first?["code"] == .string("not_ready"))
        let reset = try await fixture.reset([target], mode: "current_auto")
        #expect(try fixture.pasteResetOutcomes(reset, "reset_frames").first?["outcome"] == .string("applied"))
        #expect(fixture.model.manualEdits[target.url] == nil)
    }

    @Test func resetWholeSkipsRemovalsAndNamedPartsPreserveThem() async throws {
        let fixture = try await BatchEditFixture.openForPasteReset()
        defer { fixture.remove() }
        let target = fixture.frames[0], ordinary = fixture.frames[1]
        _ = try await fixture.adjust([fixture.pasteResetReference(target), fixture.pasteResetReference(ordinary)], [
            "light": .object(["exposure": .number(0.75)]),
            "presence": .object(["clarity": .integer(10)]),
        ])
        var edit = try #require(fixture.model.manualEdits[target.url])
        let patchID = try #require(PatchID(hex: String(repeating: "ab", count: 32)))
        let removal = Removal(patch: try PatchRef(id: patchID, width: 512, height: 1328))
        edit.adjustments = try edit.adjustments.settingRemovals([removal])
        fixture.model.manualEdits[target.url] = edit
        fixture.model.recordAgentFrameChange(for: target)
        let before = try fixture.pasteResetReference(target)
        for mode in ["original", "current_auto"] {
            let result = try await fixture.reset([target, ordinary], mode: mode)
            let outcomes = try fixture.pasteResetOutcomes(result, "reset_frames")
            #expect(outcomes[0]["code"] == .string("removals_present"))
            #expect(outcomes[1]["outcome"] == .string("applied"))
            #expect(fixture.model.manualEdits[target.url] == edit)
            #expect(try fixture.pasteResetReference(target) == before)
        }
        let reset = try await fixture.reset([target], mode: "part", part: "light")
        #expect(try fixture.pasteResetOutcomes(reset, "reset_frames").first?["outcome"] == .string("applied"))
        let after = fixture.model.manualAdjustments(for: target)
        #expect(after.exposureEV == 0 && after.presence.clarity == 10 && after.removals == [removal])
    }

    @Test func wholeResetRefusesRemovalsBeforeAnObsoletePin() async throws {
        let fixture = try await BatchEditFixture.openForPasteReset()
        defer { fixture.remove() }
        let model = fixture.model, target = fixture.frames[0]
        _ = try await fixture.adjust([fixture.pasteResetReference(target)], ["light": .object(["exposure": .number(0.75)])])
        var edit = try #require(model.manualEdits[target.url])
        let side = RemovalPatch.leastWorkingSide, pixels = side * side
        let patch = try RemovalPatch(box: .init(x: 0, y: 0, width: side, height: side), width: side, height: side,
                                     rgb: Array(repeating: 0.18, count: pixels * 3),
                                     objectAlpha: Array(repeating: 255, count: pixels),
                                     effectsAlpha: Array(repeating: 255, count: pixels))
        let removal = Removal(patch: try PatchStore(library: model.recipeLibrary).store(patch))
        edit.adjustments = try edit.adjustments.settingRemovals([removal])
        model.manualEdits[target.url] = edit
        model.recordAgentFrameChange(for: target)
        model.saveManualFrame(target)
        try await model.flushManualSaves()
        let recipeURL = RecipeStore.besideRaw(target.url)
        let recipe = try Data(contentsOf: recipeURL)
        try #require(try Recipe.decodeStrict(recipe).manual?.adjustments.removals == [removal])
        model.stockDigests[model.stockIndex(for: target)] = String(repeating: "b", count: 64)
        try #require(model.adjustmentIssue(for: target) != nil)
        let before = try fixture.pasteResetReference(target)
        let changes = fixture.state.changes.count
        fixture.manager.removeAllActions()
        for mode in ["original", "current_auto"] {
            let result = try await fixture.reset([target], mode: mode)
            let outcome = try #require(fixture.pasteResetOutcomes(result, "reset_frames").first)
            #expect(outcome["code"] == .string("removals_present"), "Whole reset mode: \(mode)")
            #expect(model.manualEdits[target.url] == edit && result.fields["step_id"] == nil)
            #expect(try fixture.pasteResetReference(target) == before)
            #expect(try Data(contentsOf: recipeURL) == recipe)
            #expect(!fixture.manager.canUndo && fixture.state.changes.count == changes)
        }
    }

    @Test func resetPartClearsOnlyTheNamedPart() async throws {
        let fixture = try await BatchEditFixture.openForPasteReset()
        defer { fixture.remove() }
        let target = fixture.frames[0]
        _ = try await fixture.adjust([fixture.pasteResetReference(target)], [
            "light": .object(["exposure": .number(0.75)]), "presence": .object(["clarity": .integer(10)]),
            "curves": .object(["tone": .object(["regions": .object(["darks": .integer(12)])])]),
            "lens": .object(["vignetting": .object(["amount": .integer(10)])]),
            "balance": .object(["warmth": .integer(12)]),
        ])
        var edit = try #require(fixture.model.manualEdits[target.url])
        let mask = Mask(components: [MaskComponent(shape: .linear(.init(full: .init(x: 0, y: 0), zero: .init(x: 1, y: 1))))])
        edit.adjustments = edit.adjustments.settingMasks(try MaskSet(masks: [mask]))
        fixture.model.manualEdits[target.url] = edit
        fixture.model.recordAgentFrameChange(for: target)
        let cases: [(String, ManualAdjustments)] = [
            ("light", edit.adjustments.clearing(.light)), ("balance", edit.adjustments.clearing(.balance)),
            ("presence", edit.adjustments.clearing(.presence)),
            ("curves", edit.adjustments.clearing(.curves)), ("lens", edit.adjustments.clearing(.lens)),
            ("masks", edit.adjustments.settingMasks(.empty)),
        ]
        for (part, expected) in cases {
            let result = try await fixture.reset([target], mode: "part", part: part)
            #expect(try fixture.pasteResetOutcomes(result, "reset_frames").first?["outcome"] == .string("applied"))
            #expect(fixture.model.manualAdjustments(for: target) == expected)
            fixture.manager.undo()
            #expect(fixture.model.manualEdits[target.url] == edit)
        }
    }

    @Test func resetCannotCommitWhileRestoringTheRoll() async throws {
        let fixture = try await BatchEditFixture.openForPasteReset()
        defer { fixture.remove() }
        let target = fixture.frames[0]
        _ = try await fixture.adjust([fixture.pasteResetReference(target)], ["light": .object(["exposure": .number(0.75)])])
        let before = try fixture.pasteResetReference(target)
        fixture.manager.removeAllActions()
        fixture.model.isRestoringManual = true
        defer { fixture.model.isRestoringManual = false }
        await #expect(throws: AgentCode.notReady) {
            try await fixture.reset([target], mode: "current_auto")
        }
        let preset = UserPreset(name: "Fixture preset", includedParts: [.light],
                                adjustments: try ManualAdjustments(exposureEV: 1.5))
        fixture.model.lookPresets = [preset]
        let source = try presetSource(preset)
        await #expect(throws: AgentCode.notReady) {
            try await fixture.paste(source, to: [target])
        }
        #expect(try fixture.pasteResetReference(target) == before)
        #expect(fixture.model.manualAdjustments(for: target).exposureEV == 0.75 && !fixture.manager.canUndo)
    }

    private func source(_ frame: Frame, in fixture: BatchEditFixture) throws -> AgentValue {
        .object(["frame": try fixture.pasteResetReference(frame).value])
    }

    private func presetSource(_ preset: UserPreset) throws -> AgentValue {
        .object(["preset": .object([
            "id": .string(preset.id.uuidString), "revision": .string(try #require(AgentReferences.presetRevision(preset))),
        ])])
    }

    private func pauseMeasurement(of frame: Frame, in fixture: BatchEditFixture) async throws -> BatchMeasurementHold {
        try fixture.replaceRaw(on: frame)
        let hold = BatchMeasurementHold()
        fixture.model.measureFrame = { await hold.measure($0) }
        do {
            try await BatchEditFixture.waitForStableRaws([frame])
            return hold
        } catch {
            hold.release()
            throw error
        }
    }

    private func waitForPreparation(_ hold: BatchMeasurementHold, of frame: Frame) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !hold.frames.contains(frame.url) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(hold.frames.contains(frame.url))
    }
}

extension BatchEditFixture {
    fileprivate static func openForPasteReset() async throws -> BatchEditFixture {
        let fixture = try await open()
        do {
            try await waitForStableRaws(fixture.frames)
            return fixture
        } catch {
            fixture.remove()
            throw error
        }
    }

    fileprivate static func waitForStableRaws(_ frames: [Frame]) async throws {
        let stamps = try frames.map { try #require(SourceStamp.of($0.url)) }
        let lastChange = try #require(stamps.map { max($0.changed, $0.modified) }.max())
        let age = Date.now.timeIntervalSince1970 - Double(lastChange) / 1e9
        try await Task.sleep(for: .seconds(max(0, 2.1 - age)))
    }

    fileprivate func pasteResetReference(_ frame: Frame) throws -> AgentFrameReference {
        _ = try SourceDigests.shared.digest(of: frame.url)
        let reference = try #require(state.references.reference(for: frame, in: model))
        try #require(reference.revision != nil)
        return reference
    }

    fileprivate func call(_ handler: AgentToolHandler, arguments: AgentObject,
                          deadline: Duration = .seconds(4),
                          checkAccess: @escaping (AgentAccess) throws(AgentCode) -> Void = { _ in }) async throws -> AgentToolResult {
        let context = try AgentToolContext(model: model, state: state, connectionID: connection,
            openingID: #require(state.references.synchronize(with: model)), stage: .two, deadline: .now + deadline,
            checkAccess: checkAccess, reportProgress: { _, _ in })
        return try await handler.run(AgentCall(tool: handler.name, arguments: arguments), context)
    }

    fileprivate func paste(_ source: AgentValue, to frames: [Frame], only parts: [String]? = nil) async throws -> AgentToolResult {
        try await paste(source, references: frames.map(pasteResetReference), only: parts)
    }

    fileprivate func paste(_ source: AgentValue, references: [AgentFrameReference],
                           only parts: [String]? = nil) async throws -> AgentToolResult {
        var arguments: AgentObject = [
            "source": source, "references": .array(references.map(\.value)), "mode": .string(parts == nil ? "all" : "only"),
        ]
        arguments["parts"] = parts.map { .array($0.map(AgentValue.string)) }
        return try await call(.pasteAdjustments, arguments: arguments)
    }

    fileprivate func reset(_ frames: [Frame], mode: String, part: String? = nil,
                            deadline: Duration = .seconds(4)) async throws -> AgentToolResult {
        var arguments: AgentObject = ["mode": .string(mode), "references": .array(try frames.map { try pasteResetReference($0).value })]
        arguments["part"] = part.map(AgentValue.string)
        return try await call(.resetFrames, arguments: arguments, deadline: deadline)
    }

    fileprivate func pasteResetOutcomes(_ result: AgentToolResult, _ tool: String) throws -> [AgentObject] {
        try #require(result.code == nil)
        let descriptor = try #require(AgentCatalogue.tools(at: .two).first { $0.name == tool })
        let projected = AgentResultBuilder.build(result, for: descriptor, stage: .two)
        try #require(projected.code == nil)
        #expect(projected.fields == result.fields)
        return try #require(projected.fields["outcomes"]?.pasteResetArray).map { try #require($0.pasteResetObject) }
    }
}

private extension AgentValue {
    var pasteResetArray: [AgentValue]? {
        if case .array(let values) = self { return values }
        return nil
    }

    var pasteResetObject: AgentObject? {
        if case .object(let fields) = self { return fields }
        return nil
    }
}

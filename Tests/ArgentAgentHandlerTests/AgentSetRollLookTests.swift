import AppKit
import ArgentAgent
@testable import ArgentApp
import ArgentCore
import ArgentRoll
import ArgentTestSupport
import Foundation
import Testing

@MainActor
struct AgentSetRollLookTests {
    @Test(arguments: [false, true])
    func proposedStockWithUnclassifiedBlockersGivesNeutralAdvice(_ mixed: Bool) async throws {
        let fixture = try await RollLookFixture.open(settledSources: true, measureFrames: true)
        defer { fixture.remove() }
        let model = fixture.model
        let frames = try #require(model.roll?.frames)
        let target = try #require(model.currentStock)
        let targetDigest = model.stockDigests[model.stockIndex]
        let alternate = try fixture.installAlternateStock()
        try model.setRollLook(for: fixture.files.roll, stockID: alternate)
        let installedAlternate = try #require(model.currentStock)
        let alternateDigest = model.stockDigests[model.stockIndex]
        let blocked = mixed ? [frames[0], frames[2], frames[4], frames[6]] : [frames[2]]
        let unsupported = blocked[0]
        let controls = model.controls
        let aim = PrintAim()
        for frame in blocked {
            let otherCause = frame == unsupported
            let stock = otherCause ? installedAlternate : target
            let digest = otherCause ? alternateDigest : "previous-\(targetDigest)"
            let baseline = AutomaticBaseline(sourceSHA256: try SourceDigests.shared.digest(of: frame.url).sha256,
                stockID: stock.id, stockDigest: digest, controls: controls, aim: aim,
                analysisVersion: ExposureAnalysis.currentVersion,
                resolverVersion: otherCause ? "fixture-unavailable-resolver" : DevelopmentResolver.currentVersion,
                baseRender: Recipe.Render(settings: controls.settings(for: stock, aim: aim), grain: .off))
            model.manualEdits[frame.url] = ManualEdit(adjustments: try ManualAdjustments(exposureEV: 1), baseline: baseline)
            try #require(model.manualIssue(for: frame) == nil)
        }

        let look = model.rollLook, edits = model.manualEdits
        let references = try blocked.prefix(3).map { try fixture.reference(for: $0).value }
        let refusal = try await fixture.call(["stock": fixture.stock(target.id)])
        let reply = AgentResultBuilder.build(refusal, for: AgentCatalogue.setRollLook, stage: .two)
        #expect(reply.code == .notReady)
        #expect(reply.fields["field"] == .string("stock"))
        #expect(reply.fields["reason"] == .string("adjustment_unavailable"))
        #expect(reply.fields["next"] == .string("Argent could not use the proposed stock with these frames’ adjustments. Tell the person which frames blocked the roll change. references lists the first frames that block the change, and frame_count says how many there are."))
        #expect(reply.fields["frame_count"] == .integer(Int64(blocked.count)))
        #expect(reply.fields["references"] == .array(references))
        #expect(model.rollLook == look && model.manualEdits == edits && fixture.state.changes.isEmpty)
        #expect(model.manualIssue(for: unsupported) == nil)

        var fields = reply.fields
        fields["code"] = .string("not_ready")
        #expect(MCPValidation.validatesToolOutput(fields, against: AgentCatalogue.rollLookBaselineRefusal.json(at: .two)))
        if mixed {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            print("P01D_NEUTRAL_ROLL_LOOK_REFUSAL " + String(decoding: try encoder.encode(fields), as: UTF8.self))
        }

        let index = try #require(model.installedStocks.firstIndex { $0.id == target.id })
        model.selectStock(index)
        let warning = DevelopmentResolver.Failure.unsupportedResolver("fixture-unavailable-resolver").errorDescription
        #expect(model.manualIssue(for: unsupported) == warning)
        #expect(model.hasManualAdjustments(unsupported) && model.manualPreparationErrors[unsupported.url] == nil)
        #expect(!model.manualIssueRequiresReapply(for: unsupported))
    }

    @Test func undoAndRedoNeverReviveRollOrFrameReferences() async throws {
        let fixture = try await RollLookFixture.open(settledSources: true)
        defer { fixture.remove() }

        let before = try fixture.revision()
        let write = ["rated_at_stops": AgentValue.integer(1)]
        let first = try await fixture.call(write, revision: before)
        try #require(first.fields["outcome"] == .string("applied"))
        let applied = try agentTestString(first.lookFields()["revision"])
        let frame = try #require(fixture.model.roll?.frames.first)
        let appliedFrame = try fixture.reference(for: frame)
        #expect(try await fixture.call(write, revision: before).code == .editChanged)

        fixture.undo.undo()
        #expect(fixture.model.controls.ratedAt == .boxSpeed)
        let afterUndo = try fixture.revision()
        #expect(afterUndo != before)
        let repeated = try await fixture.call(write, revision: before)
        #expect(repeated.code == .editChanged)
        #expect(fixture.model.controls.ratedAt == .boxSpeed)
        #expect(fixture.state.changes.count == 1)

        fixture.undo.redo()
        #expect(fixture.model.controls.ratedAt == .oneStopOver)
        #expect(try await fixture.call(write, revision: applied).code == .editChanged)
        #expect(throws: AgentCode.editChanged) {
            try fixture.state.references.resolve(appliedFrame, in: fixture.model, forWrite: true)
        }
    }

    @Test func puttingTheRollLookBackInvalidatesEvenAnOverriddenFrame() async throws {
        let fixture = try await RollLookFixture.open(settledSources: true)
        defer { fixture.remove() }
        let model = fixture.model
        let frame = try #require(model.roll?.frames.first)
        model.setRestoredFrameControls(FrameControls(ratedAt: .twoStopsUnder), url: frame.url)
        let before = model.rollLook
        let rollRevision = try fixture.revision()
        let frameReference = try fixture.reference(for: frame)

        try model.setRollLook(for: fixture.files.roll, controls: RollControls(ratedAt: .oneStopOver))
        try model.setRollLook(for: fixture.files.roll, controls: before.controls)

        #expect(model.rollLook == before)
        #expect(model.controls(for: frame).ratedAt == .twoStopsUnder)
        #expect(try await fixture.call(["rated_at_stops": .integer(1)], revision: rollRevision).code == .editChanged)
        #expect(throws: AgentCode.editChanged) {
            try fixture.state.references.resolve(frameReference, in: model, forWrite: true)
        }
        try await model.flushManualSaves()
    }

    @Test func stockAndControlsChangeTogetherWithAnOpenFrame() async throws {
        let fixture = try await RollLookFixture.open(settledSources: true)
        defer { fixture.remove() }
        let model = fixture.model
        let mono = MonochromeFilm.stocks
        let stocks = model.installedStocks + mono
        model.films?.reloadStocks(stocks)
        model.stockDigests = stocks.map(\.digest)

        model.showFrame()
        let frame = try #require(model.shownFrame)
        let follower = try #require(model.roll?.frames.first { $0.url != frame.url })
        let own = FrameControls(ratedAt: .oneStopOver, stock: mono[1].id)
        model.setRestoredFrameControls(own, url: frame.url)
        await model.manualSaveTasks[frame.url]?.value
        let selection = model.selected
        let unchangedOutput = model.output
        let before = model.rollLook
        let revision = try fixture.revision()
        let reference = try fixture.reference(for: follower)
        let beforeCount = model.agentEdits.changeCount(for: follower.url)
        let result = try await fixture.call([
            "stock": fixture.stock(mono[0].id),
            "rated_at_stops": .integer(1), "lab_balance": .string("cool"),
            "monochrome_filter": .string("orange"), "paper_grade": .integer(4),
        ])
        #expect(result.code == nil)
        #expect(result.fields["save"] == .string("saved"))
        let look = try result.lookFields()
        #expect(look["stock_id"] == .string(mono[0].id))
        #expect(look["rendered_stock_id"] == .string(mono[0].id))
        #expect(look["rated_at_stops"] == .integer(1))
        #expect(look["lab_balance"] == .string("cool"))
        #expect(look["monochrome_filter"] == .string("orange"))
        #expect(look["paper_grade"] == .integer(4))

        #expect(model.stock(for: follower)?.id == mono[0].id)
        #expect(model.controls(for: follower) == RollControls(ratedAt: .oneStopOver, labBalance: .cool,
                                                                monochromeFilter: .orange, paperGrade: .hard))
        #expect(throws: AgentCode.editChanged) {
            try fixture.state.references.resolve(reference, in: model, forWrite: true)
        }
        let afterCount = model.agentEdits.changeCount(for: follower.url)
        #expect(afterCount > beforeCount)
        #expect(model.stock(for: frame)?.id == mono[1].id)
        #expect(model.frameControls(frame) == own)
        #expect(model.output.grain == unchangedOutput.grain)
        #expect(model.output.halation == unchangedOutput.halation)
        #expect(model.selected == selection && model.shownFrame == frame && model.workspacePage == .roll)

        let step = try #require(fixture.state.changes.first)
        let rollChange = try #require(step.rollLook)
        #expect(result.fields["step_id"] == .string(step.id.uuidString))
        #expect(step.connectionID == fixture.connection && step.openingID == fixture.opening)
        #expect(rollChange.folder == model.roll?.folder)
        #expect(rollChange.before == before)
        #expect(rollChange.revisions.before == revision)
        #expect(.string(rollChange.revisions.after) == look["revision"])
        #expect(fixture.undo.undoActionName == "Agent: Roll Look")
        #expect(fixture.undo.groupingLevel == 0 && fixture.undo.groupsByEvent)

        fixture.undo.undo()
        #expect(model.rollLook == before && !fixture.undo.canUndo)
        #expect(model.frameControls(frame) == own)
        #expect(model.selected == selection && model.shownFrame == frame && model.workspacePage == .roll)
        #expect(model.stock(for: follower)?.id == before.stockID)
        #expect(model.agentEdits.changeCount(for: follower.url) > afterCount)
        try await model.flushManualSaves()
    }

    @Test func rejectsStaleOpeningStaleLookAndUnavailableStockVersions() async throws {
        let fixture = try await RollLookFixture.open()
        defer { fixture.remove() }
        let before = try fixture.revision()
        let toy = try fixture.stock("toy")
        let request = ["rated_at_stops": AgentValue.integer(-1)]
        try fixture.model.setRollLook(for: fixture.files.roll, controls: RollControls(labBalance: .warm))
        let old = try await fixture.call(request, revision: before)
        #expect(old.code == .editChanged)
        #expect(old.fields["field"] == .string("revision"))
        let staleOpening = try await fixture.call(request, opening: UUID())
        #expect(staleOpening.code == .rollChanged)
        let missing = try await fixture.call(["stock": .object([
            "id": .string("user-absent"), "revision": .string(before),
        ])])
        #expect(missing.code == .stockMissing && missing.fields["field"] == .string("stock"))

        let beforeReload = try fixture.revision()
        let manifest = fixture.files.stocks.appendingPathComponent("toy/\(Stock.manifestName)")
        let data = try Data(contentsOf: manifest)
        var stock = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var negative = try #require(stock["negative"] as? [String: Any])
        var encoding = try #require(negative["logEncoding"] as? [String: Any])
        encoding["midGray"] = 0.23
        negative["logEncoding"] = encoding
        stock["negative"] = negative
        try JSONSerialization.data(withJSONObject: stock).write(to: manifest)
        fixture.model.reloadUserStocks()
        #expect(try fixture.revision() != beforeReload)

        let changed = try await fixture.call(["stock": toy])
        #expect(changed.code == .stockChanged && changed.fields["field"] == .string("stock"))
        #expect(fixture.model.controls == RollControls(labBalance: .warm))
        #expect(fixture.state.changes.isEmpty)
    }

    @Test func validatesTheFieldsAndLeavesARepeatedValueAlone() async throws {
        let fixture = try await RollLookFixture.open()
        defer { fixture.remove() }
        for key in ["monochrome_filter", "paper_grade"] {
            let valid: AgentValue = key == "paper_grade" ? .integer(3) : .string("red")
            let refused = try await fixture.call([key: valid])
            #expect(refused.code == .invalidArguments && refused.fields["field"] == .string(key))
        }
        for key in ["grain", "halation"] {
            #expect(try await fixture.call([key: .integer(50)]).code == .invalidArguments)
        }
        let range = try await fixture.call(["rated_at_stops": .integer(2)])
        #expect(range.code == .outOfRange && range.fields["minimum"] == .integer(-2))
        #expect(range.fields["maximum"] == .integer(1))
        #expect(try await fixture.call([:]).code == .invalidArguments)
        #expect(try await fixture.call(["stock": .object(["id": .string("toy")])]).code == .invalidArguments)
        let before = try fixture.revision()
        let unchanged = try await fixture.call(["rated_at_stops": .integer(0)])
        #expect(unchanged.fields["outcome"] == .string("unchanged"))
        #expect(unchanged.fields["step_id"] == nil && unchanged.fields["save"] == nil)
        #expect(try fixture.revision() == before)
        #expect(fixture.state.changes.isEmpty && !fixture.undo.canUndo)
    }

    /// The native capture light renders as no light on a stock whose native entry is its exposure transform, yet the roll
    /// keeps the light the call names by id, since a frame on a stock of its own renders the roll's light through that
    /// stock. On the roll's stock the frame's render is the stock's own.
    @Test func theNativeCaptureLightIsKeptByIDAndRendersAsNoLight() async throws {
        let fixture = try await RollLookFixture.open()
        defer { fixture.remove() }
        let model = fixture.model
        let id = try fixture.installLayerLogStock()
        let switched = try await fixture.call(["stock": try fixture.stock(id), "capture_illuminant_id": .string("daylight")])
        #expect(switched.code == nil)
        #expect(model.currentStock?.id == id && model.controls.captureIlluminantID == "daylight")
        let stock = try #require(model.currentStock)
        var none = model.controls
        none.captureIlluminantID = nil
        #expect(model.controls.settings(for: stock).captureIlluminantID == nil)
        #expect(model.controls.settings(for: stock) == none.settings(for: stock))
        let tungsten = try await fixture.call(["capture_illuminant_id": .string("tungsten-3200k")])
        #expect(tungsten.code == nil && model.controls.captureIlluminantID == "tungsten-3200k")
        let native = try await fixture.call(["capture_illuminant_id": .string("daylight")])
        #expect(native.code == nil && model.controls.captureIlluminantID == "daylight")
        #expect(try native.lookFields()["capture_illuminant_id"] == .string("daylight"))
        let unknown = try await fixture.call(["capture_illuminant_id": .string("sodium")])
        #expect(unknown.code == .invalidArguments && unknown.fields["field"] == .string("capture_illuminant_id"))
    }

    /// The roll's capture light is every frame's. Switching the roll to a stock whose native light it is keeps it by id,
    /// so a frame on a stock of its own, where that light is not native, still renders under it rather than under its own
    /// native light; on the roll's stock it renders as no light.
    @Test func aStockSwitchKeepsTheRollsLightForAFrameOnAStockOfItsOwn() async throws {
        let fixture = try await RollLookFixture.open()
        defer { fixture.remove() }
        let model = fixture.model
        let frame = try #require(model.roll?.frames.first)
        let daylight = try fixture.installLayerLogStock()
        let tungsten = try fixture.installLayerLogStock(id: "fixture-layer-log-tungsten", name: "Fixture Tungsten",
                                                        native: "tungsten-3200k")
        try model.setRollLook(for: fixture.files.roll, stockID: tungsten,
                              controls: RollControls(captureIlluminantID: "daylight"))
        #expect(model.controls.captureIlluminantID == "daylight")
        model.setRestoredFrameControls(FrameControls(stock: tungsten), url: frame.url)

        try model.setRollLook(for: fixture.files.roll, stockID: daylight)
        #expect(model.currentStock?.id == daylight && model.controls.captureIlluminantID == "daylight")
        let roll = try #require(model.currentStock)
        let own = try #require(model.stock(for: frame))
        #expect(own.id == tungsten)
        #expect(model.controls(for: frame).settings(for: own).captureIlluminantID == "daylight")
        #expect(model.controls.settings(for: roll).captureIlluminantID == nil)

        // The agent names the roll stock's native light the same way.
        let cleared = try await fixture.call(["capture_illuminant_id": .null])
        #expect(cleared.code == nil && model.controls(for: frame).settings(for: own).captureIlluminantID == nil)
        let named = try await fixture.call(["capture_illuminant_id": .string("daylight")])
        #expect(named.code == nil && model.controls.captureIlluminantID == "daylight")
        #expect(model.controls(for: frame).settings(for: own).captureIlluminantID == "daylight")
    }

    @Test func aPristineRollKeepsItsLookAfterReopen() async throws {
        let fixture = try await RollLookFixture.open()
        defer { fixture.remove() }
        let id = try fixture.installAlternateStock()
        let result = try await fixture.call([
            "stock": fixture.stock(id), "rated_at_stops": .integer(-2), "lab_balance": .string("warm"),
        ])
        #expect(result.code == nil && result.fields["save"] == .string("saved"))
        let frames = try #require(fixture.model.roll?.frames)
        #expect(frames.allSatisfy { RecipeStore.read(for: $0, library: fixture.files.library) == nil })

        let reopened = agentFixtureModel(fixture.files)
        await reopened.open(fixture.files.roll)
        await reopened.manualRestoreTask?.value
        #expect(reopened.rollLook == fixture.model.rollLook)
        #expect(reopened.currentStock?.id == id)
        #expect(reopened.controls == RollControls(ratedAt: .twoStopsUnder, labBalance: .warm))
    }

    @Test func aSaveFailureKeepsTheAppliedChangeAndReportsItWithoutThePath() async throws {
        let fixture = try await RollLookFixture.open()
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.files.library, withIntermediateDirectories: true)
        try Data().write(to: fixture.files.library.appendingPathComponent("Roll Looks"))
        let result = try await fixture.call(["lab_balance": .string("neutral")])
        #expect(result.code == nil && result.fields["outcome"] == .string("applied"))
        #expect(result.fields["save"] == .string("save_failed") && fixture.undo.canUndo)
        #expect(result.fields["next"] == AgentResultBuilder.error(.saveFailed).fields["next"])
        #expect(fixture.model.controls.labBalance == .neutral)
        let wire = String(decoding: try JSONEncoder().encode(result.fields), as: UTF8.self)
        #expect(!wire.contains(fixture.files.root.path))
    }

    @Test(arguments: ["stock", "rated_at_stops", "lab_balance"])
    func retryingTheSameLookSaveLeavesOneStep(_ field: String) async throws {
        let fixture = try await RollLookFixture.open()
        defer { fixture.remove() }
        let model = fixture.model
        let value: AgentValue
        switch field {
        case "stock": value = try fixture.stock(fixture.installAlternateStock())
        case "rated_at_stops": value = .integer(1)
        default: value = .string("neutral")
        }
        let request = [field: value]
        let before = model.rollLook
        let beforeRevision = try fixture.revision()

        model.isRestoringManual = true
        let duringRestore = try await fixture.call(request)
        model.isRestoringManual = false
        #expect(duringRestore.code == .notReady)
        #expect(model.rollLook == before)
        #expect(try fixture.revision() == beforeRevision)
        #expect(fixture.state.changes.isEmpty && !fixture.undo.canUndo)

        let blocked = fixture.files.library.appendingPathComponent("Roll Looks")
        try FileManager.default.createDirectory(at: fixture.files.library, withIntermediateDirectories: true)
        try Data().write(to: blocked)
        let applied = try await fixture.call(request)
        #expect(applied.fields["outcome"] == .string("applied"))
        #expect(applied.fields["save"] == .string("save_failed"))
        let step = try #require(applied.fields["step_id"])
        let revision = try fixture.revision()
        let changed = model.rollLook
        #expect(changed != before && revision != beforeRevision)
        #expect(fixture.undo.undoCount == 1)

        let receipt = SavedRollLook.file(for: fixture.files.roll, library: fixture.files.library)
        let failedRetry = try await fixture.call(request, revision: revision)
        #expect(failedRetry.code == nil && failedRetry.fields["outcome"] == .string("unchanged"))
        #expect(failedRetry.fields["save"] == .string("save_failed"))
        #expect(failedRetry.fields["next"] == applied.fields["next"])
        #expect(failedRetry.fields["step_id"] == nil)
        #expect(fixture.state.changes.map { AgentValue.string($0.id.uuidString) } == [step])
        #expect(fixture.undo.undoCount == 1)
        #expect(try fixture.revision() == revision)
        #expect(SavedRollLook.read(from: receipt) == nil)

        try FileManager.default.removeItem(at: blocked)
        let retry = try await fixture.call(request, revision: revision)
        #expect(retry.fields["outcome"] == .string("unchanged"))
        #expect(retry.fields["step_id"] == nil && retry.fields["save"] == nil && retry.fields["next"] == nil)
        #expect(fixture.state.changes.map { AgentValue.string($0.id.uuidString) } == [step])
        #expect(fixture.undo.undoCount == 1)
        #expect(try fixture.revision() == revision)
        #expect(SavedRollLook.read(from: receipt)?.look == changed)

        let unchanged = try await fixture.call(request, revision: revision)
        #expect(unchanged.fields["outcome"] == .string("unchanged"))
        #expect(unchanged.fields["step_id"] == nil && unchanged.fields["save"] == nil)
        #expect(fixture.undo.undoCount == 1)

        fixture.undo.undo()
        #expect(model.rollLook == before && !fixture.undo.canUndo)
    }

    @Test func stockSwitchRefusesStaleBaselinesAndPreservesTheRestOfTheRequestForRecovery() async throws {
        let fixture = try await RollLookFixture.open(settledSources: true, measureFrames: true)
        defer { fixture.remove() }
        let model = fixture.model
        let frames = try #require(model.roll?.frames)
        let independent = try #require(frames.first)
        let followers = frames.dropFirst().prefix(2)
        try #require(followers.count == 2)
        let stock = try #require(model.currentStock)
        let digest = model.stockDigests[model.stockIndex]
        let controls = model.controls
        let alternate = try fixture.installAlternateStock()
        try model.setRollLook(for: fixture.files.roll, stockID: alternate)

        var negative = LUT3D.identity(size: 2)
        negative.values[0] = 0.125
        try negative.binaryData().write(to: fixture.files.stocks.appendingPathComponent("toy/negative.lut3d"))
        model.reloadUserStocks()
        let target = try #require(model.installedStocks.firstIndex { $0.id == stock.id })
        try #require(model.stockDigests[target] != digest)
        let aim = PrintAim()
        for follower in followers {
            let sha = try SourceDigests.shared.digest(of: follower.url).sha256
            let baseline = AutomaticBaseline(sourceSHA256: sha, stockID: stock.id, stockDigest: digest,
                controls: controls, aim: aim, analysisVersion: ExposureAnalysis.currentVersion,
                baseRender: Recipe.Render(settings: controls.settings(for: stock, aim: aim), grain: .off))
            model.manualEdits[follower.url] = ManualEdit(adjustments: try ManualAdjustments(exposureEV: 1),
                baseline: baseline)
            try #require(model.frameControls(follower).stock == nil)
            try #require(model.adjustmentIssue(for: follower) == nil)
        }
        let independentStock = try #require(model.installedStocks.first { $0.id == alternate })
        model.setRestoredFrameControls(FrameControls(stock: alternate), url: independent.url)
        let independentControls = model.controls(for: independent)
        let independentBaseline = AutomaticBaseline(sourceSHA256: try SourceDigests.shared.digest(of: independent.url).sha256,
            stockID: alternate, stockDigest: model.stockDigests[model.stockIndex(for: independent)],
            controls: independentControls, aim: aim, analysisVersion: ExposureAnalysis.currentVersion,
            baseRender: Recipe.Render(settings: independentControls.settings(for: independentStock, aim: aim), grain: .off))
        model.manualEdits[independent.url] = ManualEdit(adjustments: try ManualAdjustments(exposureEV: 1, highlights: 10),
            baseline: independentBaseline, curveVersion: ManualRenderSettings.exposedBaseVersion)
        await model.prepareManualAdjustments(for: independent)
        try #require(model.canAdjust(independent))
        #expect(model.maskCompilerGate(for: independent) == .needsUpdate)
        model.saveManualFrame(independent)
        try await model.flushManualSaves()
        let beforeRecipe = try await RecipeWriter.shared.load(for: independent, library: model.recipeLibrary)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let beforeBaseline = try encoder.encode(#require(beforeRecipe?.manual?.baseline))
        fixture.undo.removeAllActions()

        let look = model.rollLook
        let revision = try fixture.revision()
        let references = try frames.map(fixture.reference)
        let edits = model.manualEdits
        let frameControls = frames.map(model.frameControls)
        try #require(look.controls.labBalance != .warm)
        let request = [
            "stock": try fixture.stock(stock.id),
            "lab_balance": AgentValue.string("warm"),
        ]

        let refusal = try await fixture.call(request, revision: revision)
        let result = AgentResultBuilder.build(refusal, for: AgentCatalogue.setRollLook, stage: .two)
        try #require(result.code == .notReady)
        #expect(result.fields["field"] == .string("stock"))
        #expect(result.fields["reason"] == .string("baseline_outdated"))
        #expect(result.fields["next"] == .string("Ask the person to make this stock change in Argent themselves. Each frame whose edit cannot use the new stock then shows a warning with a button, usually Update Automatic Baseline. Ask them to follow those warnings until those frames show none, and to leave other frames as they are. references lists the first frames that block this change, and frame_count says how many there are. Then call status and send any other parts of this change again."))
        #expect(result.fields["reference"] == nil)
        #expect(result.fields["frame_count"] == .integer(2))
        #expect(try result.fields["references"] == .array(followers.map { try fixture.reference(for: $0).value }))
        var refusalFields = result.fields
        refusalFields["code"] = .string("not_ready")
        let schema = AgentCatalogue.rollLookBaselineRefusal.json(at: .two)
        #expect(MCPValidation.validatesToolOutput(refusalFields, against: schema))
        var oldFields = refusalFields
        oldFields["frame_count"] = nil
        oldFields["references"] = nil
        oldFields["reference"] = try fixture.reference(for: #require(followers.first)).value
        #expect(!MCPValidation.validatesToolOutput(oldFields, against: schema))
        print("P01D_BASELINE_REFUSAL " + String(decoding: try encoder.encode(refusalFields), as: UTF8.self))
        #expect(model.rollLook == look)
        #expect(try fixture.revision() == revision)
        #expect(try frames.map(fixture.reference) == references)
        #expect(model.manualEdits == edits && frames.map(model.frameControls) == frameControls)
        #expect(fixture.state.changes.isEmpty && !fixture.undo.canUndo)

        try #require(model.shownFrame == nil)
        fixture.undo.groupsByEvent = false
        model.selectStock(target)
        #expect(model.rollLook.stockID == stock.id)
        for follower in followers {
            #expect(model.manualIssue(for: follower) == DevelopmentResolver.Failure.stockChanged(stock.displayName).errorDescription)
            #expect(model.manualPreparationErrors[follower.url] == nil)
            #expect(!model.manualIssueRequiresReapply(for: follower) && model.hasManualAdjustments(follower))
        }
        #expect(model.stock(for: independent)?.id == alternate)
        #expect(model.manualIssue(for: independent) == nil)
        #expect(model.canAdjust(independent) && model.maskCompilerGate(for: independent) == .needsUpdate)

        for follower in followers {
            fixture.undo.beginUndoGrouping()
            defer { fixture.undo.endUndoGrouping() }
            model.updateAutomaticBaseline(for: follower)
            let replacement = try #require(model.baselineReplacementTasks[follower.url])
            await replacement.value
        }
        try await model.flushManualSaves()
        for follower in followers {
            let updated = try #require(model.manualEdits[follower.url])
            #expect(updated.baseline.stockDigest == model.stockDigests[target])
            #expect(updated.adjustments == edits[follower.url]?.adjustments)
            #expect(model.manualIssue(for: follower) == nil && model.canAdjust(follower))
        }

        let recovered = model.rollLook
        let recoveredEdits = model.manualEdits
        let recoveredReferences = try frames.map(fixture.reference)
        let status = try await fixture.statusLook()
        let recoveredRevision = try agentTestString(status["revision"])
        #expect(status["stock_id"] == .string(stock.id))
        #expect(status["lab_balance"] == .string(look.controls.labBalance.agentValue.rawValue))
        let undoCount = fixture.undo.undoCount
        let stale = try await fixture.call(request, revision: revision)
        #expect(stale.code == .editChanged && stale.fields["step_id"] == nil)
        #expect(model.rollLook == recovered && model.manualEdits == recoveredEdits)
        #expect(try frames.map(fixture.reference) == recoveredReferences)
        #expect(try fixture.revision() == recoveredRevision)

        let sameStock = try await fixture.call(["stock": fixture.stock(stock.id)], revision: recoveredRevision)
        #expect(sameStock.code == nil && sameStock.fields["outcome"] == .string("unchanged"))
        #expect(sameStock.fields["step_id"] == nil && fixture.state.changes.isEmpty)
        #expect(fixture.undo.undoCount == undoCount)
        #expect(try fixture.revision() == recoveredRevision)

        let balance = try await fixture.call(["lab_balance": .string("warm")], revision: recoveredRevision)
        #expect(balance.code == nil && balance.fields["outcome"] == .string("applied"))
        #expect(balance.fields["save"] == .string("saved"))
        #expect(try balance.lookFields()["lab_balance"] == .string("warm"))
        try #require(fixture.state.changes.count == 1)
        let step = try #require(fixture.state.changes.first)
        #expect(balance.fields["step_id"] == .string(step.id.uuidString))
        #expect(fixture.undo.undoCount == undoCount + 1)
        #expect(model.rollLook.stockID == stock.id && model.rollLook.controls.labBalance == .warm)
        #expect(model.manualEdits == recoveredEdits)
        try await model.flushManualSaves()
        let saved = try await RecipeWriter.shared.load(for: independent, library: model.recipeLibrary)
        #expect(try encoder.encode(#require(saved?.manual?.baseline)) == beforeBaseline)
    }

    @Test func restorationAndGesturesBlockTheCommit() async throws {
        let fixture = try await RollLookFixture.open()
        defer { fixture.remove() }
        let model = fixture.model
        let before = model.rollLook
        let request = ["rated_at_stops": AgentValue.integer(-1)]

        var checks = 0
        let restoring = try await fixture.call(request, checkAccess: { access throws(AgentCode) in
            if case .edits = access {
                checks += 1
                if checks == 2 { model.isRestoringManual = true }
            }
        })
        #expect(checks == 2 && restoring.code == .notReady)
        model.isRestoringManual = false

        model.beginHalationAdjusting(for: nil)
        let gesture = try await fixture.call(request)
        #expect(gesture.code == .frameBusy && model.halationAdjusting == .roll)
        model.endHalationAdjusting()

        fixture.undo.groupsByEvent = false
        fixture.undo.beginUndoGrouping()
        let busy = try await fixture.call(request)
        #expect(busy.code == .appBusy && fixture.undo.groupingLevel == 1)
        fixture.undo.endUndoGrouping()
        #expect(model.rollLook == before && fixture.state.changes.isEmpty)
    }

    @Test func labBalancesOfferFourModesAndRejectRetiredSceneMatchingNames() async throws {
        let fixture = try await RollLookFixture.open(settledSources: true, measureFrames: true)
        defer { fixture.remove() }
        let model = fixture.model
        let frame = try #require(model.roll?.frames.first)
        _ = try #require(await model.settledDecision())

        for retired in ["auto_scene_color", "auto_common_print", "auto_material_print"] {
            let refused = try await fixture.call(["lab_balance": .string(retired)])
            #expect(refused.code == .invalidArguments && refused.fields["field"] == .string("lab_balance"))

            let reference = try fixture.reference(for: frame)
            let batchArgs: AgentObject = [
                "references": .array([reference.value]),
                "look": .object(["lab_balance": .string(retired)]),
            ]
            #expect(AgentCatalogue.batchAdjustmentInputError(batchArgs, stage: .two)?.code == .invalidArguments)
            let frameRefused = try await fixture.adjustFrame(batchArgs)
            #expect(frameRefused.code == .invalidArguments)
        }

        let warm = try await fixture.call(["lab_balance": .string("warm")])
        #expect(warm.code == nil && warm.fields["outcome"] == .string("applied"))
        #expect(try warm.lookFields()["lab_balance"] == .string("warm"))
        #expect(model.controls.labBalance == .warm)
        #expect(try await fixture.statusLook()["lab_balance"] == .string("warm"))
        #expect(try await fixture.frameLabBalance(for: frame) == .object([
            "source": .string("roll"), "value": .string("warm"),
        ]))

        let overrideRef = try fixture.reference(for: frame)
        let overrideReply = try await fixture.adjustFrame([
            "references": .array([overrideRef.value]),
            "look": .object(["lab_balance": .string("auto")]),
        ])
        #expect(overrideReply.code == nil)
        #expect(try overrideReply.firstOutcome()["outcome"] == .string("applied"))
        #expect(try await fixture.frameLabBalance(for: frame) == .object([
            "source": .string("frame"), "value": .string("auto"),
        ]))

        let clearRef = try fixture.reference(for: frame)
        let clearReply = try await fixture.adjustFrame([
            "references": .array([clearRef.value]),
            "look": .object(["lab_balance": .null]),
        ])
        #expect(clearReply.code == nil)
        #expect(try clearReply.firstOutcome()["outcome"] == .string("applied"))
        #expect(try await fixture.frameLabBalance(for: frame) == .object([
            "source": .string("roll"), "value": .string("warm"),
        ]))
        try await model.flushManualSaves()
    }
}

@MainActor
private struct RollLookFixture {
    let files: AgentFixtureRoll
    let model: RollModel
    let state: AgentState
    let undo: UndoManager
    let connection: UUID
    let opening: UUID

    static func open(settledSources: Bool = false, measureFrames: Bool = false) async throws -> Self {
        let files = try AgentFixtureRoll.make()
        do {
            if settledSources { try await Task.sleep(for: .milliseconds(2100)) }
            let model = agentFixtureModel(files)
            if measureFrames {
                model.measureFrame = { frame in
                    guard let source = SourceStamp.of(frame.url) else { return .stopped }
                    let analysis = ExposureAnalysis(meanStops: -1, validWeight: 1, grayEstimate: [0, 0, 0])
                    return .measured(FrameMeasurement(analysis: analysis, source: source), nil)
                }
            }
            await model.open(files.roll)
            await model.manualRestoreTask?.value
            let state = AgentState()
            let opening = try #require(state.references.synchronize(with: model))
            let connection = state.connect(hostName: "Roll Look Test")
            state.connections[connection]?.grant = .allowed(.init(openingID: opening, changeEdits: true, seePreviews: false))
            let undo = UndoManager()
            model.manualUndoManager = undo
            return Self(files: files, model: model, state: state, undo: undo,
                        connection: connection, opening: opening)
        } catch {
            try? files.remove()
            throw error
        }
    }

    func remove() { try? files.remove() }

    func installAlternateStock() throws -> String {
        let id = "fixture-alternate"
        let destination = files.stocks.appendingPathComponent(id)
        try FileManager.default.copyItem(at: files.stocks.appendingPathComponent("toy"), to: destination)
        let manifest = destination.appendingPathComponent(Stock.manifestName)
        var stock = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
        stock["id"] = id
        stock["displayName"] = "Fixture Alternate"
        try JSONSerialization.data(withJSONObject: stock).write(to: manifest)
        model.reloadUserStocks()
        return id
    }

    /// A schema 3 layer-log stock whose native light's entry is its exposure transform, as every stock is baked since
    /// 2026-12-08, with the other of daylight and tungsten 3200 K besides, as a transform of its own.
    func installLayerLogStock(id: String = "fixture-layer-log", name: String = "Fixture Layer Log",
                              native: String = "daylight") throws -> String {
        let folder = files.stocks.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let ramp = LUT3D.identity(size: 3)
        let negative = try LUT3D.parseCube("DOMAIN_MIN -12 -12 -12\nDOMAIN_MAX 11 11 11\n" + ramp.cubeText(title: "negative"))
            .binaryData()
        let print = ramp.binaryData()
        try negative.write(to: folder.appendingPathComponent("negative.lut3d"))
        try print.write(to: folder.appendingPathComponent("print.lut3d"))
        let rows: [[Double]] = [[1.55, -0.68, 0.13], [-0.03, 0.88, 0.15], [0.01, 0, 0.99]]
        var illuminants: [String: Any] = [:]
        for (light, displayName) in [("daylight", "D55"), ("tungsten-3200k", "Tungsten 3200 K")] {
            let own = light == native
            illuminants[light] = ["displayName": displayName, "matrix": rows,
                                  "targetGain": own ? [1, 1, 1] : [0.7, 0.45, 0.2],
                                  "cameraGray": own ? [1, 1, 1] : [1.29, 0.92, 0.47]]
        }
        let manifest: [String: Any] = [
            "schema": 3, "id": id, "displayName": name, "modelledFilm": "Synthetic 400", "status": "datasheet",
            "boxSpeed": 400, "densityRange": 2.5, "emulationRevision": "fixture",
            "negative": ["file": "negative.cube", "binary": "negative.lut3d", "size": 3, "coordinateSpace": "layerLog",
                         "exposureEncoding": ["stopsBelowMidGray": 12, "stopsAboveMidGray": 11, "midGray": 0.18],
                         "exposureTransform": ["matrix": rows, "softFloorEpsilon": 0.02, "nativeReferenceGray": [1, 1, 1]]],
            "print": ["file": "print.cube", "binary": "print.lut3d", "size": 3, "exposurePerUnit": [0.8, 0.82, 0.79],
                      "medium": "reflection"],
            "captureResponse": ["nativeIlluminant": native, "illuminants": illuminants],
            "assets": ["negative.lut3d": Stock.sha256Hex(negative), "print.lut3d": Stock.sha256Hex(print)],
        ]
        try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
            .write(to: folder.appendingPathComponent(Stock.manifestName))
        model.reloadUserStocks()
        let stock = try #require(model.installedStocks.first { $0.id == id })
        try #require(stock.captureIlluminant(native) == nil)
        try #require(illuminants.keys.allSatisfy { $0 == native || stock.captureIlluminant($0) == $0 })
        return id
    }

    func stock(_ id: String) throws -> AgentValue {
        let index = try #require(model.installedStocks.firstIndex { $0.id == id })
        let revision = try #require(AgentReferences.stockRevision(model.installedStocks[index],
                                                                  renderDigest: model.stockDigests[index]))
        return .object(["id": .string(id), "revision": .string(revision)])
    }

    func revision() throws -> String {
        try #require(state.references.rollLook(in: model).revision)
    }

    func reference(for frame: Frame) throws -> AgentFrameReference {
        _ = try SourceDigests.shared.digest(of: frame.url)
        try #require(SourceDigests.shared.known(frame.url) != nil)
        let reference = try #require(state.references.reference(for: frame, in: model))
        try #require(reference.revision != nil)
        return reference
    }

    private func context(checkAccess: @escaping (AgentAccess) throws(AgentCode) -> Void) -> AgentToolContext {
        AgentToolContext(model: model, state: state, connectionID: connection, openingID: opening,
            stage: .two, deadline: ContinuousClock.now + .seconds(2), checkAccess: checkAccess, reportProgress: { _, _ in })
    }

    func statusLook() async throws -> AgentObject {
        let result = try await AgentToolHandler.status.run(AgentCall(tool: "status"), context(checkAccess: { _ in }))
        let descriptor = try #require(AgentCatalogue.tools(at: .two).first { $0.name == "status" })
        let status = AgentResultBuilder.build(result, for: descriptor, stage: .two)
        try #require(status.code == nil)
        let roll = try agentTestObject(status.fields["roll"])
        return try agentTestObject(roll["look"])
    }

    func frameLabBalance(for frame: Frame) async throws -> AgentValue {
        let reference = try reference(for: frame)
        let result = try await AgentToolHandler.getFrame.run(
            AgentCall(tool: "get_frame", arguments: ["frame": reference.value]),
            context(checkAccess: { _ in })
        )
        let descriptor = try #require(AgentCatalogue.tools(at: .two).first { $0.name == "get_frame" })
        let projected = AgentResultBuilder.build(result, for: descriptor, stage: .two)
        try #require(projected.code == nil)
        let look = try agentTestObject(projected.fields["look"])
        return try #require(look["lab_balance"])
    }

    func adjustFrame(_ arguments: AgentObject) async throws -> AgentToolResult {
        let call = AgentCall(tool: "adjust_frames", arguments: arguments)
        let result: AgentToolResult
        do {
            result = try await AgentToolHandler.adjustFrames.run(call, context(checkAccess: { _ in }))
        } catch let code as AgentCode {
            return AgentResultBuilder.error(code, busy: model.agentBusyReason)
        }
        let descriptor = try #require(AgentCatalogue.tools(at: .two).first { $0.name == "adjust_frames" })
        return AgentResultBuilder.build(result, for: descriptor, stage: .two)
    }

    func call(_ changes: AgentObject, revision expected: String? = nil, opening target: UUID? = nil,
              checkAccess: @escaping (AgentAccess) throws(AgentCode) -> Void = { _ in }) async throws -> AgentToolResult {
        var arguments = changes
        arguments["opening_id"] = .string((target ?? opening).uuidString)
        arguments["revision"] = .string(try expected ?? revision())
        let call = AgentCall(tool: "set_roll_look", arguments: arguments)
        let result: AgentToolResult
        do {
            result = try await AgentToolHandler.setRollLook.run(call, context(checkAccess: checkAccess))
        } catch let code as AgentCode {
            return AgentResultBuilder.error(code, busy: model.agentBusyReason)
        }
        if result.code != nil { return result }
        let descriptor = AgentCatalogue.setRollLook
        let projected = AgentResultBuilder.build(result, for: descriptor, stage: .two)
        #expect(projected.fields == result.fields)
        #expect(projected.pictures.isEmpty)
        return projected
    }
}

private extension AgentToolResult {
    func lookFields() throws -> AgentObject { try agentTestObject(fields["look"]) }

    func firstOutcome() throws -> AgentObject {
        guard case .array(let outcomes)? = fields["outcomes"], let first = outcomes.first else {
            return try agentTestObject(nil)
        }
        return try agentTestObject(first)
    }
}

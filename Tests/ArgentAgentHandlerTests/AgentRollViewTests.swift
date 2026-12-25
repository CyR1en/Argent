import ArgentAgent
@testable import ArgentApp
import ArgentCore
import ArgentRoll
import ArgentTestSupport
import CoreGraphics
import Foundation
import ImageIO
import Testing

@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct AgentRollViewTests {
    @Test func pagesTheRollInCaptureOrderAndKeepsThePersonsView() async throws {
        let fixture = try await Fixture(count: 14)
        defer { fixture.remove() }
        let model = fixture.model
        model.flagFilter = .flagged
        let selected = model.selectedFrame
        let page = try await fixture.run("view_roll")
        let first = try photoMap(page, key: "tiles")
        #expect(first.count == 12)
        #expect(try first.map { try AgentFrameReference(#require($0["reference"])).frameID } ==
                fixture.references(fixture.frames.prefix(12)).map(\.frameID))
        #expect(Set(try first.map { try agentTestString($0["id"]) }).count == 12)
        #expect(first.allSatisfy { $0["picture"] == .string("edited") && $0["measurements"] != .null })

        let cursor = try #require(page.fields["next_cursor"])
        let next = try await fixture.run("view_roll", ["cursor": cursor])
        let last = try photoMap(next, key: "tiles")
        #expect(try last.map { try AgentFrameReference(#require($0["reference"])).frameID } ==
                fixture.references(fixture.frames.suffix(2)).map(\.frameID))
        #expect(next.fields["next_cursor"] == .null)
        #expect(model.selectedFrame == selected && model.flagFilter == .flagged)

        let refused = try await fixture.run("view_roll", ["page_size": .integer(49)])
        #expect(refused.code == .outOfRange && refused.pictures.isEmpty)
        #expect(refused.fields["field"] == .string("arguments.page_size"))
        #expect(refused.fields["minimum"] == .integer(1) && refused.fields["maximum"] == .integer(48))
        await model.open(fixture.files.duplicateNamesRoll)
        await model.manualRestoreTask?.value
        let stale = try await fixture.run("view_roll", ["cursor": cursor])
        #expect(stale.code == .rollChanged && stale.pictures.isEmpty)
    }

    @Test func aFilterDrawsOnlyItsFramesAndAnEmptySheetHasNoPicture() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let model = fixture.model, frames = fixture.frames
        for index in [1, 4, 6] { model.setFlag(true, for: frames[index]) }
        model.flagFilter = .unflagged
        let selected = model.selectedFrame
        func drawn(_ result: AgentToolResult) throws -> [UUID] {
            try photoMap(result, key: "tiles").map { try AgentFrameReference(#require($0["reference"])).frameID }
        }
        func ids(_ places: [Int]) throws -> [UUID] { try places.map { try fixture.reference(frames[$0]).frameID } }

        let first = try await fixture.run("view_roll", ["only": .string("flagged"), "page_size": .integer(2)])
        #expect(try drawn(first) == ids([1, 4]))
        let cursor = try #require(first.fields["next_cursor"])
        model.setFlag(false, for: frames[1])
        model.setFlag(true, for: [frames[2], frames[5]])
        let rest = try await fixture.run("view_roll", ["only": .string("flagged"), "cursor": cursor])
        #expect(try drawn(rest) == ids([5, 6]) && rest.fields["next_cursor"] == .null)
        let shown = try await fixture.run("view_roll", ["only": .string("shown")])
        #expect(try drawn(shown) == model.shownFrames.map { try fixture.reference($0).frameID })
        #expect(model.flagFilter == .unflagged && model.selectedFrame == selected)

        fixture.release = nil
        let empty = try await fixture.run("view_roll", ["only": .string("edited")]) { _, _ in
            Issue.record("An empty sheet asked for a picture")
            throw AgentCode.internalError
        }
        #expect(empty.code == nil && empty.pictures.isEmpty)
        #expect(empty.fields == ["tiles": .array([]), "pixel_size": .null, "next_cursor": .null, "pending": .integer(0)])
        let descriptor = try #require(AgentCatalogue.tools(at: .two).first { $0.name == "view_roll" })
        #expect(MCPValidation.validatesToolOutput(empty.fields, against: descriptor.outputSchema.json(at: .two)))
        let release = try #require(fixture.release)
        #expect(release() == nil)
        fixture.previews = false
        #expect(release() == .previewsNotAllowed)
        #expect(try await fixture.run("view_roll", ["only": .string("edited")]).code == .previewsNotAllowed)

        let unknown = try await fixture.run("view_roll", ["only": .string("all")])
        #expect(unknown.code == .invalidArguments && unknown.fields["field"] == .string("arguments.only"))
    }

    @Test func aFullPageOfFortyEightTilesUsesOnePictureAndLeavesOneFrame() async throws {
        let fixture = try await Fixture(count: 49)
        defer { fixture.remove() }
        let page = try await fixture.run("view_roll", ["page_size": .integer(48)])
        let tiles = try photoMap(page, key: "tiles")
        #expect(tiles.count == 48 && page.pictures.count == 1)
        let cursor = try #require(page.fields["next_cursor"])
        let next = try await fixture.run("view_roll", ["page_size": .integer(48), "cursor": cursor])
        let last = try photoMap(next, key: "tiles")
        #expect(last.count == 1 && next.fields["next_cursor"] == .null)
    }

    @Test func aSheetOfLongNamesHasFewerTilesAndTheNextGoesOnFromIt() async throws {
        let fixture = try await Fixture(count: 56, suffix: String(repeating: "📷", count: 112))
        defer { fixture.remove() }
        let page = try await fixture.run("view_roll", ["page_size": .integer(48)])
        let next = try await fixture.run("view_roll", ["page_size": .integer(48), "cursor": #require(page.fields["next_cursor"])])
        for reply in [page, next] { #expect(try agentTestTextBytes(reply.fields) <= AgentCatalogue.resultTextMaximum) }
        let tiles = try photoMap(page, key: "tiles") + photoMap(next, key: "tiles")
        #expect(tiles.map { $0["name"] } == fixture.frames.map { AgentResultBuilder.label($0.name) } && next.fields["next_cursor"] == .null)
    }

    @Test func measuresTheUnlabelledTileAndMarksNeutralWithOneReferencePerName() async throws {
        let fixture = try await Fixture(duplicates: true, measured: false)
        defer { fixture.remove() }
        #expect(fixture.frames.map(\.name) == ["DSC00001", "DSC00001"])
        let reply = try await fixture.run("view_roll") { _, request in
            guard case .neutral = request.picture else { throw AgentCode.internalError }
            #expect(request.space == .sRGB && request.pixels == 256 && !request.printLimits)
            return try fixture.render(request, shade: 0.4)
        }
        let tiles = try photoMap(reply, key: "tiles")
        let references = try tiles.map { try AgentFrameReference(#require($0["reference"])) }
        #expect(Set(references.map(\.frameID)).count == 2)
        #expect(Set(try tiles.map { try agentTestString($0["id"]) }).count == 2)
        #expect(tiles.map { $0["name"] } == [.string("DSC00001"), .string("DSC00001")])
        #expect(tiles.allSatisfy { $0["picture"] == .string("neutral") })
        let tile = try Self.grayPicture(side: 256, shade: 0.4)
        let measurement = try #require(FrameMeasurements.measure(tile))
        let numbers = AgentFrameLook.measurements(measurement, region: AgentFrameLook.Crop.full)
        #expect(tiles.map { $0["measurements"] } == [numbers, numbers])

        let sheet = try jpeg(reply)
        let full = try #require(FrameMeasurements.measure(sheet))
        #expect(full.channelMeans.red < measurement.channelMeans.red)
        let footer = CGRect(x: 0, y: 264.0 / Double(sheet.height), width: 1, height: 24.0 / Double(sheet.height))
        let label = try #require(FrameMeasurements.measure(sheet, region: footer))
        #expect(label.luminance.p95 > 0.1)

        let partial = try await fixture.run("view_roll") { _, request in
            if request.frame.url == fixture.frames[0].url { throw OffWindowPreviews.Failure.unavailable }
            return try fixture.render(request)
        }
        let mapped = try photoMap(partial, key: "tiles")
        #expect(mapped[0]["reference"] == tiles[0]["reference"] && mapped[0]["issue"] == .string("preview_unavailable"))
        #expect(mapped[0]["measurements"] == .null && mapped[1]["measurements"] == numbers)
    }

    @Test func trimsFileNamesAndKeepsThemOnOneLine() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let prefix = String(repeating: "a", count: 10)
        let name = prefix + "\n" + String(repeating: "b", count: 289)
        let url = fixture.frames[0].url.deletingLastPathComponent().appendingPathComponent(name + ".ARW")
        let synthetic = Frame(id: 0, url: url, info: fixture.frames[0].info)
        let tile = AgentRollView.Target(frame: synthetic, look: .contact, title: "")
        #expect(tile.fileName == .string(prefix + " " + String(repeating: "b", count: 109)))
    }

    @Test func comparisonsReportTheStockRevisionThatWasRendered() async throws {
        let fixture = try await Fixture(extraStocks: true)
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frames[0]
        let index = model.stockIndex(for: frame)
        let installed = try #require(AgentRollView.StockChoice(index: index, in: model))
        let folder = fixture.files.root.appendingPathComponent(installed.id)
        try FileManager.default.copyItem(at: fixture.files.stocks.appendingPathComponent(installed.id), to: folder)
        let manifest = folder.appendingPathComponent(Stock.manifestName)
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
        json["displayName"] = "Archived print"
        json["halation"] = ["strength": 0.015, "greenShare": 0.25, "radiusMicrometres": 180]
        try JSONSerialization.data(withJSONObject: json).write(to: manifest)
        let stock = try Stock.load(from: folder)
        try #require(stock.digest != model.stockDigests[index])
        let archive = fixture.files.root.appendingPathComponent("Archive")
        _ = try StockArchive.archive(stockAt: folder, into: archive)
        model.stockArchive = StockArchive(roots: [archive])
        let controls = model.controls(for: frame), aim = PrintAim()
        let baseline = AutomaticBaseline(sourceSHA256: try SourceDigests.read(frame.url).sha256, stockID: stock.id,
                                         stockDigest: stock.digest, controls: controls, aim: aim, analysisVersion: "fixture",
                                         baseRender: Recipe.Render(settings: controls.settings(for: stock, aim: aim), grain: .off))
        model.manualEdits[frame.url] = ManualEdit(adjustments: try ManualAdjustments(exposureEV: 1), baseline: baseline)
        let reference = try fixture.reference(frame)
        let comparison = try await fixture.run("compare_frames", [
            "reference": reference.value, "mode": .string("starting_point"),
        ], reuse: true) { _, request in
            guard case .film(_, _, let pin?) = request.picture else { throw AgentCode.internalError }
            #expect(pin.digest == stock.digest)
            return try fixture.render(request)
        }
        let revision = try #require(AgentReferences.stockRevision(stock))
        let archived = AgentValue.object(["id": .string(stock.id), "revision": .string(revision), "name": .string(stock.displayName)])
        #expect(try photoMap(comparison, key: "panels").map { $0["stock"] } == [archived, archived])

        let other = try #require(AgentRollView.StockChoice(index: (index + 1) % model.installedStocks.count, in: model))
        let choices = [installed, other].map { AgentValue.object(["id": .string($0.id), "revision": .string($0.revision)]) }
        let trial = try await fixture.run("compare_frames", [
            "reference": reference.value, "mode": .string("stocks"), "stocks": .array(choices),
        ], reuse: true) { _, request in
            guard case .film(_, _, nil) = request.picture else { throw AgentCode.internalError }
            return try fixture.render(request)
        }
        #expect(try photoMap(trial, key: "panels").map { $0["stock"] } == [installed.value, other.value])
        #expect(model.manualEdits[frame.url]?.baseline == baseline)
    }

    @Test func comparesThreeStockTrialsAtOneScaleWithoutAnEditOrAnUndo() async throws {
        let fixture = try await Fixture(extraStocks: true)
        defer { fixture.remove() }
        let model = fixture.model
        let frame = fixture.frames[0]
        let reference = try fixture.reference(frame)
        let stockIndex = model.stockIndex(for: frame)
        let installed = try #require(model.installedStocks[safe: stockIndex])
        let digest = try #require(model.stockDigests[safe: stockIndex])
        let raw = try SourceDigests.read(frame.url)
        let lens = LensSettings.default.settingDistortion(isOn: false)
        let aim = PrintAim(level: 0.7)
        let controls = model.controls(for: frame)
        let baseline = AutomaticBaseline(sourceSHA256: raw.sha256, stockID: installed.id, stockDigest: digest,
                                         controls: controls, aim: aim, analysisVersion: "fixture",
                                         baseRender: Recipe.Render(settings: controls.settings(for: installed, aim: aim), grain: .off))
        model.manualEdits[frame.url] = ManualEdit(adjustments: try ManualAdjustments(exposureEV: 1, lens: lens),
                                                 baseline: baseline)
        let undo = UndoManager()
        model.manualUndoManager = undo
        let edit = model.manualEdits[frame.url]
        let recipes = model.manualRecipes
        let selection = model.selectedFrame
        let stocks = try model.installedStocks.indices.map { index in
            try #require(AgentRollView.StockChoice(index: index, in: model))
        }
        try #require(stocks.count == 3)
        let choices = stocks.map { AgentValue.object(["id": .string($0.id), "revision": .string($0.revision)]) }
        var renderOrder: [Int] = []
        let result = try await fixture.run("compare_frames", [
            "reference": reference.value, "mode": .string("stocks"), "stocks": .array(choices),
            "try_settings": .object(["exposure": .number(1.5)]),
        ]) { _, request in
            guard case .film(let index, let settings, _) = request.picture else { throw AgentCode.internalError }
            #expect(request.frame == frame && request.pixels == 512 && request.space == .sRGB)
            #expect(settings.manual.adjustments.exposureEV == 1.5 && settings.lens == lens)
            #expect(settings.manual.referenceStops == baseline.aim.level && settings.grainSeed == frame.grainSeed)
            renderOrder.append(index)
            return try fixture.render(request, shade: 0.2 + Double(index) * 0.2)
        }
        let panels = try photoMap(result, key: "panels")
        #expect(renderOrder == stocks.map(\.index))
        #expect(panels.map { $0["id"] } == [.string("A"), .string("B"), .string("C")])
        #expect(panels.allSatisfy { $0["name"] == .string(frame.name) })
        #expect(panels.map { $0["stock"] } == stocks.map { $0.value })
        #expect(panels.allSatisfy { $0["pixel_size"] == panels[0]["pixel_size"] })
        #expect(model.manualEdits[frame.url] == edit && model.manualRecipes == recipes)
        #expect(model.stockIndex(for: frame) == stockIndex && model.selectedFrame == selection)
        #expect(!undo.canUndo && !undo.canRedo)

        let beforeAfter = try await fixture.run("compare_frames", [
            "reference": reference.value, "mode": .string("starting_point"),
        ])
        let pair = try photoMap(beforeAfter, key: "panels")
        #expect(pair.map { $0["picture"] } == [.string("starting_point"), .string("edited")])
        #expect(pair[0]["starting_point"] == .string("auto"))

        let stale = try await fixture.run("compare_frames", [
            "reference": reference.value, "mode": .string("stocks"), "stocks": .array([
                choices[0], .object(["id": .string(stocks[1].id), "revision": .string(String(repeating: "0", count: 64))]),
            ]),
        ])
        #expect(stale.code == .stockChanged && stale.pictures.isEmpty)
    }

    @Test func comparesAdjacentFramesInCaptureOrderAndRejectsTooManyStocks() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let anchor = try fixture.reference(fixture.frames[1])
        let result = try await fixture.run("compare_frames", ["reference": anchor.value, "mode": .string("neighbours")])
        let panels = try photoMap(result, key: "panels")
        #expect(panels.map { $0["reference"] } == fixture.references(fixture.frames.prefix(3)).map(\.value))
        let first = try fixture.reference(fixture.frames[0])
        let edge = try await fixture.run("compare_frames", ["reference": first.value, "mode": .string("neighbours")])
        #expect(try photoMap(edge, key: "panels").count == 2)

        let choice = AgentValue.object(["id": .string("toy"), "revision": .string(String(repeating: "0", count: 64))])
        let refused = try await fixture.run("compare_frames", ["reference": anchor.value, "mode": .string("stocks"),
                                                               "stocks": .array(Array(repeating: choice, count: 5))])
        #expect(refused.code == .tooLarge && refused.pictures.isEmpty)
        #expect(refused.fields["field"] == .string("arguments.stocks") && refused.fields["limit"] == .integer(4))
    }

    @Test func bothViewsWaitForTheSavedRollBeforeRendering() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let model = fixture.model
        let container = try agentTestContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let service = AgentService(container: container)
        service.start(for: model)
        do {
            try service.setEnabled(true)
            let connection = service.state.connect(hostName: "roll restore fixture")
            let waiting = await service.dispatch(AgentCall(tool: "status"), from: connection, stage: .two)
            try #require(waiting?.code == .waitingForPerson)
            let opening = try #require(service.state.openingID)
            try #require(service.allow(connection, opening: opening, changeEdits: false, seePreviews: true))
            let frame = fixture.frames[1]
            let reference = try #require(service.state.references.reference(for: frame, in: model))
            let calls = [
                AgentCall(tool: "view_roll", arguments: ["page_size": .integer(1)]),
                AgentCall(tool: "compare_frames", arguments: ["mode": .string("neighbours"), "reference": reference.value]),
            ]
            var renders = 0
            let render: AgentFrameLook.Render = { _, request in
                renders += 1
                return try fixture.render(request)
            }
            let handlers = [AgentRollView.handler(render: render), AgentFrameComparison.handler(render: render)]
            model.isRestoringManual = true
            defer { model.isRestoringManual = false }
            for (call, handler) in zip(calls, handlers) {
                let result = try #require(await service.dispatch(call, from: connection, stage: .two, handler: handler))
                #expect(result.code == .notReady && result.pictures.isEmpty)
            }
            #expect(renders == 0)
            model.isRestoringManual = false
            for (call, handler) in zip(calls, handlers) {
                let result = try #require(await service.dispatch(call, from: connection, stage: .two, handler: handler))
                #expect(result.code == nil && result.pictures.count == 1)
            }
            #expect(renders == 4)
            for call in calls {
                let late = AgentToolHandler(call.tool) { _, _ in throw AgentCode.appBusy }
                let result = try #require(await service.dispatch(call, from: connection, stage: .two, handler: late))
                #expect(result.code == .appBusy)
                #expect(result.fields["next"] == .string("Argent is preparing other previews. Wait for them to finish, then try again."))
            }
        } catch {
            await service.stop()
            throw error
        }
        await service.stop()
    }

    @Test func aComparisonWaitsForTheSheetBeforeIt() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let first = Task {
            try await fixture.run("view_roll", ["page_size": .integer(1)]) { _, request in
                entered.continuation.yield(())
                var hold = release.stream.makeAsyncIterator()
                _ = await hold.next()
                return try fixture.render(request)
            }
        }
        defer {
            entered.continuation.finish()
            release.continuation.finish()
            first.cancel()
        }
        var admission = entered.stream.makeAsyncIterator()
        try #require(await admission.next() != nil)
        var renders = 0
        let reference = try fixture.reference(fixture.frames[0]).value
        let second = Task {
            try await fixture.run("compare_frames", ["reference": reference, "mode": .string("starting_point")]) { _, request in
                renders += 1
                return try fixture.render(request)
            }
        }
        defer { second.cancel() }
        try await Task.sleep(for: .milliseconds(100))
        #expect(renders == 0)
        release.continuation.finish()
        let sheet = try await first.value, comparison = try await second.value
        #expect(sheet.pictures.count == 1 && comparison.code == nil && comparison.pictures.count == 1 && renders == 2)
    }

    @Test func previewConsentAndEveryRawAreCheckedAtRelease() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        fixture.previews = false
        let denied = try await fixture.run("view_roll", ["page_size": .integer(2)]) { _, _ in
            Issue.record("Renderer ran without preview permission")
            throw AgentCode.internalError
        }
        #expect(denied.code == .previewsNotAllowed && denied.pictures.isEmpty)
        fixture.previews = true
        let allowed = try await fixture.run("view_roll", ["page_size": .integer(2)])
        #expect(allowed.code == nil && allowed.pictures.count == 1)
        let release = try #require(fixture.release)
        #expect(release() == nil)
        fixture.previews = false
        #expect(release() == .previewsNotAllowed)
        fixture.previews = true
        try Data("Replacement fixture".utf8).write(to: fixture.frames[1].url, options: .atomic)
        #expect(release() == .sourceUnavailable)
        await fixture.model.open(fixture.files.duplicateNamesRoll)
        #expect(release() == .rollChanged)
        fixture.release = nil
    }

    @Test(.enabled(if: geteuid() != 0, "File permissions must restrict reads"))
    func anUnreadableRawLeavesItsTileUnavailable() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let raw = fixture.frames[1].url
        let unreadable = try fixture.reference(fixture.frames[1])
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: raw.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: raw.path) }
        try #require(SourceStamp.of(raw) != nil && !FileManager.default.isReadableFile(atPath: raw.path))

        let sheet = try await fixture.run("view_roll", ["page_size": .integer(2)])
        let tiles = try photoMap(sheet, key: "tiles")
        #expect(tiles.count == 2 && tiles[0]["picture"] == .string("edited"))
        #expect(tiles[1]["issue"] == .string("source_unavailable") && tiles[1]["measurements"] == .null)
        #expect(try AgentFrameReference(#require(tiles[1]["reference"])).frameID == unreadable.frameID)

        let strict = try await fixture.run("compare_frames", [
            "reference": unreadable.value, "mode": .string("starting_point"),
        ])
        #expect(strict.code == .sourceUnavailable && strict.pictures.isEmpty)
    }

    @Test func waitsForEverySourceToSettleBeforeRenderingAPage() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let frame = fixture.frames[1]
        let old = try fixture.reference(frame)
        try Data("Replacement fixture".utf8).write(to: frame.url, options: .atomic)
        let page = ["page_size": AgentValue.integer(2)]
        let pending = try await fixture.run("view_roll", page) { _, _ in
            Issue.record("Rendering began while a source was unsettled")
            throw AgentCode.internalError
        }
        #expect(pending.code == .notReady && pending.pictures.isEmpty)
        #expect(pending.fields["reason"] == .string("raw_settling"))
        #expect(try AgentFrameReference(#require(pending.fields["reference"])).frameID == old.frameID)

        try await Task.sleep(for: .milliseconds(2100))
        let ready = try await fixture.run("view_roll", page)
        let tiles = try photoMap(ready, key: "tiles")
        let current = try AgentFrameReference(#require(tiles[1]["reference"]))
        #expect(current == (try fixture.reference(frame)))
        #expect(current.revision != nil && current.revision != old.revision)
    }

    @Test(arguments: ["view_roll", "compare_frames"])
    func returnsCompletedPicturesBeforeTheDeadlineAndFinishesOnRetry(_ tool: String) async throws {
        let count = tool == "view_roll" ? 48 : 3
        let fixture = try await Fixture(count: max(count, 8))
        defer { fixture.remove() }
        let arguments: AgentObject = tool == "view_roll" ? ["page_size": .integer(Int64(count))] : [
            "reference": try fixture.reference(fixture.frames[1]).value, "mode": .string("neighbours"),
        ]
        let mapKey = tool == "view_roll" ? "tiles" : "panels"
        let unready = try await fixture.run(tool, arguments, budget: .seconds(2)) { _, request in
            try await Task.sleep(for: .seconds(3))
            return try fixture.render(request)
        }
        #expect(unready.code == .timedOut && unready.pictures.isEmpty)

        let began = ContinuousClock.now
        let first = try await fixture.run(tool, arguments, budget: .seconds(2), reuse: true) { _, request in
            if request.frame != fixture.frames[0] { try await Task.sleep(for: .seconds(3)) }
            return try fixture.render(request, shade: 0.25)
        }
        #expect(ContinuousClock.now - began < .seconds(2))
        let parts = try photoMap(first, key: mapKey)
        #expect(parts.count == count && first.fields["pending"] == .integer(Int64(count - 1)))
        #expect(first.fields["next"] != nil)
        #expect(parts[0]["picture"] == .string("edited"))
        #expect(parts.dropFirst().allSatisfy {
            $0["picture"] == .null && $0["measurements"] == .null && $0["issue"] == .string("not_ready")
        })

        let repeatReply = try await fixture.run(tool, arguments, reuse: true) { _, request in
            try fixture.render(request, shade: 0.75)
        }
        let finished = try photoMap(repeatReply, key: mapKey)
        #expect(repeatReply.fields["pending"] == .integer(0) && repeatReply.fields["next"] == nil)
        #expect(finished.allSatisfy { $0["picture"] == .string("edited") })
        #expect(finished[0]["measurements"] == parts[0]["measurements"])
        #expect(finished[1]["measurements"] != parts[0]["measurements"])

        let changed = fixture.frames[0]
        fixture.model.manualEdits[changed.url] = try agentTestEdit(SourceDigests.read(changed.url).sha256, exposure: 2)
        let afterEdit = try await fixture.run(tool, arguments, reuse: true) { _, request in
            try fixture.render(request, shade: 0.5)
        }
        let updated = try photoMap(afterEdit, key: mapKey)
        #expect(updated[0]["reference"] != finished[0]["reference"])
        #expect(updated[0]["measurements"] != finished[0]["measurements"])
        #expect(updated[1]["measurements"] == finished[1]["measurements"])

        fixture.previews = false
        let refused = try await fixture.run(tool, arguments, reuse: true)
        #expect(refused.code == .previewsNotAllowed && refused.pictures.isEmpty)
    }

    @Test func reportsASupersededEditAndRefusesUncachedDevelopAndOversizedReplies() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let frame = fixture.frames[0]
        let reference = try fixture.reference(frame)
        let page = ["page_size": AgentValue.integer(1)]
        let edited = try await fixture.run("view_roll", page) { _, request in
            let picture = try fixture.render(request)
            fixture.model.manualEdits[frame.url] = try agentTestEdit(SourceDigests.read(frame.url).sha256, exposure: 2)
            return picture
        }
        let tile = try #require(photoMap(edited, key: "tiles").first)
        #expect(tile["reference"] == reference.value && tile["frame_changed"] == .bool(true))
        fixture.model.manualEdits[frame.url] = nil

        let films = try #require(fixture.model.films)
        films.isDevelopRunning = true
        let developing = try await fixture.run("view_roll", page, render: AgentFrameLook.render)
        films.isDevelopRunning = false
        #expect(developing.code == .developing && developing.pictures.isEmpty)

        for (limits, field) in [(AgentFrameView.Limits(pictureBytes: 1), "picture_bytes"),
                                (AgentFrameView.Limits(textBytes: 1), "text_bytes")] {
            let refused = try await fixture.run("view_roll", page, limits: limits)
            #expect(refused.code == .tooLarge && refused.pictures.isEmpty)
            #expect(refused.fields["field"] == .string(field) && refused.fields["limit"] == .integer(1))
        }
    }

    private nonisolated static let cc0 = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("samples/ILCE-7M4_DSC06676_FullFrame-LossLess-Compressed-Small.ARW")

    @Test(.enabled(if: FileManager.default.fileExists(atPath: cc0.path), "Stage the verified CC0 samples"))
    func rendersTwelveTilesAndThreeStockTrialsFromTheVerifiedSample() async throws {
        try #require(try SourceDigests.read(Self.cc0).sha256 == "cbbd0930c7d8706dff84c68a2004454266e6fd0d8354f5f76a106b5d776e0223")
        let fixture = try await Fixture(count: 12, extraStocks: true, raw: Self.cc0)
        defer { fixture.remove() }
        let (roll, _) = try await completePictures("tiles", count: 12) {
            try await fixture.run("view_roll", reuse: true, render: AgentFrameLook.render)
        }
        let repeated = try await fixture.run("view_roll", reuse: true) { films, request in
            Issue.record("The completed roll asked the renderer for another tile")
            return try await AgentFrameLook.render(films, request)
        }
        #expect(repeated.fields == roll.fields && repeated.pictures == roll.pictures)
        let sheet = try jpeg(roll)
        #expect(roll.fields["pixel_size"] == AgentFrameLook.size(sheet.width, sheet.height))

        let frame = fixture.frames[0]
        let stock = fixture.model.stockIndex(for: frame)
        let stocks = try fixture.model.installedStocks.indices.map { index in
            let choice = try #require(AgentRollView.StockChoice(index: index, in: fixture.model))
            return AgentValue.object(["id": .string(choice.id), "revision": .string(choice.revision)])
        }
        let arguments: AgentObject = [
            "mode": .string("stocks"), "reference": try fixture.reference(frame).value, "stocks": .array(stocks),
        ]
        let (comparison, panels) = try await completePictures("panels", count: 3) {
            try await fixture.run("compare_frames", arguments, reuse: true, render: AgentFrameLook.render)
        }
        #expect(panels.allSatisfy { $0["pixel_size"] == panels[0]["pixel_size"] })
        #expect(panels[0]["measurements"] != panels[1]["measurements"])
        #expect(panels[1]["measurements"] != panels[2]["measurements"])
        let image = try jpeg(comparison)
        #expect(comparison.fields["pixel_size"] == AgentFrameLook.size(image.width, image.height))
        #expect(fixture.model.stockIndex(for: frame) == stock && fixture.model.manualEdits[frame.url] == nil)
    }

    @Test func stageTwoExamplesConformToTheirSchemas() throws {
        for name in ["view_roll", "compare_frames"] {
            #expect(!AgentCatalogue.tools(at: .one).contains { $0.name == name })
            let tool = try #require(AgentCatalogue.tools(at: .two).first { $0.name == name })
            let example = try #require(tool.example)
            #expect(tool.readOnly)
            #expect(AgentCatalogue.rollViewInputError(example.arguments, tool: name) == nil)
            #expect(MCPValidation.validatesToolOutput(example.result, against: tool.outputSchema.json(at: .two)))
        }
    }

    private func completePictures(_ key: String, count: Int,
                                  request: () async throws -> AgentToolResult) async throws -> (AgentToolResult, [AgentObject]) {
        var previous: [AgentObject] = []
        var previousPending = count
        var retriedWithoutProgress = false
        while true {
            let result = try await request()
            let entries = try photoMap(result, key: key)
            try #require(entries.count == count)

            var pending = 0
            for entry in entries {
                if entry["issue"] == .string("not_ready") {
                    pending += 1
                    #expect(entry["picture"] == .null && entry["measurements"] == .null)
                } else {
                    #expect(entry["picture"] == .string("edited"))
                    #expect(entry["measurements"] != nil && entry["measurements"] != .null)
                }
            }
            for (old, current) in zip(previous, entries) {
                #expect(old["id"] == current["id"] && old["reference"] == current["reference"])
                if old["picture"] == .string("edited") { #expect(old == current) }
            }
            try #require(pending < count)
            try #require(result.fields["pending"] == .integer(Int64(pending)))
            if pending == 0 {
                #expect(result.fields["next"] == nil)
                return (result, entries)
            }

            let next = try agentTestString(result.fields["next"])
            try #require(next == "Repeat the same call to fill the remaining pictures.")
            print("\(key): \(count - pending) ready, \(pending) pending. \(next)")
            try #require(pending <= previousPending)
            let madeProgress = pending < previousPending
            try #require(madeProgress || !retriedWithoutProgress,
                         "\(key) still has \(pending) pending pictures after two calls without progress")
            retriedWithoutProgress = !madeProgress
            previousPending = pending
            previous = entries
        }
    }

    private func photoMap(_ result: AgentToolResult, key: String) throws -> [AgentObject] {
        try #require(result.code == nil)
        try #require(result.pictures.count == 1)
        guard case .array(let entries)? = result.fields[key] else { throw AgentCode.internalError }
        return try entries.map { try agentTestObject($0) }
    }

    private func jpeg(_ result: AgentToolResult) throws -> CGImage {
        let jpeg = try #require(result.pictures.first)
        let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.colorSpace?.name == CGColorSpace.sRGB)
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
        for key in [kCGImagePropertyExifDictionary, kCGImagePropertyGPSDictionary, kCGImagePropertyIPTCDictionary] {
            #expect(properties[key as String] == nil)
        }
        return image
    }

    private static func grayPicture(side: Int, shade: Double) throws -> CGImage {
        let height = side * 3 / 4
        let canvas = try #require(CGContext(data: nil, width: side, height: height, bitsPerComponent: 8,
                                           bytesPerRow: 0, space: OutputSpace.sRGB.colorSpace,
                                           bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.setFillColor(red: shade, green: shade, blue: shade, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: side, height: height))
        return try #require(canvas.makeImage())
    }

    @MainActor private final class Fixture {
        let files: AgentFixtureRoll
        let model: RollModel
        let frames: [Frame]
        let state = AgentState()
        let tiles = AgentRollView.TileCache()
        var previews = true
        var release: AgentReplyRelease?

        init(count: Int = 8, suffix: String = "", duplicates: Bool = false, measured: Bool = true, extraStocks: Bool = false,
             raw: URL? = nil) async throws {
            files = try AgentFixtureRoll.make()
            do {
                let folder = raw == nil ? (duplicates ? files.duplicateNamesRoll : files.roll)
                    : files.root.appendingPathComponent("CC0")
                if raw != nil { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
                for index in (raw == nil ? 8 : 0)..<count {
                    let source = raw ?? files.roll.appendingPathComponent("DSC00001.ARW")
                    let name = String(format: "DSC%05d", index + 1) + suffix + ".ARW"
                    try FileManager.default.copyItem(at: source, to: folder.appendingPathComponent(name))
                }
                if raw != nil { try await Task.sleep(for: .milliseconds(2100)) }
                if extraStocks {
                    for index in 1...2 { try Self.addStock(index, to: files.stocks) }
                }
                model = agentFixtureModel(files)
                model.measureFrame = { _ in .stopped }
                await model.open(folder)
                await model.manualRestoreTask?.value
                frames = try #require(model.roll?.frames)
                for frame in frames {
                    let verified = try SourceDigests.read(frame.url)
                    if raw == nil { model.manualReadySources[frame.url] = verified }
                    if measured {
                        let analysis = ExposureAnalysis(meanStops: 0.2, validWeight: 1)
                        model.record(FrameMeasurement(analysis: analysis, source: verified.source), for: frame)
                    }
                }
            } catch {
                try? files.remove()
                throw error
            }
        }

        func remove() {
            release = nil
            try? files.remove()
        }

        func reference(_ frame: Frame) throws -> AgentFrameReference {
            try #require(state.references.reference(for: frame, in: model))
        }

        func references(_ frames: ArraySlice<Frame>) -> [AgentFrameReference] {
            frames.compactMap { state.references.reference(for: $0, in: model) }
        }

        func render(_ request: OffWindowPreviews.Request, shade: Double = 0.4) throws -> AgentFrameLook.Rendered {
            let source = try #require(SourceStamp.of(request.frame.url))
            let image = try AgentRollViewTests.grayPicture(side: request.pixels, shade: shade)
            let limits = PrintLimits(white: SIMD3(repeating: 239), black: SIMD3(repeating: 5))
            return AgentFrameLook.Rendered(image: image, source: source, limits: request.printLimits ? limits : nil)
        }

        func run(_ name: String, _ arguments: AgentObject = [:], limits: AgentFrameView.Limits = .init(),
                 budget: Duration = .seconds(20), reuse: Bool = false,
                 render: AgentFrameLook.Render? = nil) async throws -> AgentToolResult {
            if let refusal = AgentCatalogue.rollViewInputError(arguments, tool: name) { return refusal }
            let opening = try #require(state.references.synchronize(with: model))
            let context = AgentToolContext(model: model, state: state, connectionID: UUID(), openingID: opening, stage: .two,
                                           deadline: ContinuousClock.now.advanced(by: budget),
                                           checkAccess: { [weak self] _ throws(AgentCode) in
                                               if self?.previews != true { throw .previewsNotAllowed }
                                           }, reportProgress: { _, _ in }, setReplyRelease: { [weak self] in self?.release = $0 })
            let render = render ?? { _, request in try self.render(request) }
            let handler = name == "view_roll" ? AgentRollView.handler(limits: limits, cache: reuse ? tiles : nil, render: render)
                : AgentFrameComparison.handler(limits: limits, cache: reuse ? tiles : nil, render: render)
            let result: AgentToolResult
            do {
                result = try await handler.run(AgentCall(tool: name, arguments: arguments), context)
            } catch let code as AgentCode {
                result = AgentResultBuilder.error(code)
            }
            let descriptor = try #require(AgentCatalogue.tools(at: .two).first { $0.name == name })
            return AgentResultBuilder.build(result, for: descriptor, stage: .two)
        }

        private static func addStock(_ index: Int, to library: URL) throws {
            let source = library.appendingPathComponent("toy")
            let folder = library.appendingPathComponent("trial-\(index)")
            try FileManager.default.copyItem(at: source, to: folder)
            let manifest = folder.appendingPathComponent(Stock.manifestName)
            let bytes = try Data(contentsOf: manifest)
            var json = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            json["id"] = "trial-\(index)"
            json["displayName"] = "Trial \(index)"
            json["boxSpeed"] = 400 * index
            try JSONSerialization.data(withJSONObject: json).write(to: manifest)
            let values = LUT3D.identity(size: 2).values.map { $0 * Float(1 + index) / 4 }
            let print = try LUT3D(size: 2, values: values)
            try print.binaryData().write(to: folder.appendingPathComponent("print.lut3d"))
        }
    }
}

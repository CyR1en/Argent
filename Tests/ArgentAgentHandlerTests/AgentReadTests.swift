import ArgentAgent
@testable import ArgentApp
import ArgentCore
import ArgentRoll
import ArgentTestSupport
import Foundation
import Testing

@MainActor
struct AgentReadTests {
    @Test func pagesCaptureOrderAcrossFilterAndRejectsCursorAfterReopening() async throws {
        try await withSession { fixture, model, service in
            let first = fixture.roll.appendingPathComponent("DSC00008.ARW")
            try addRawLayout(to: first)
            let last = fixture.roll.appendingPathComponent("DSC00001.ARW")
            var raw = try Data(contentsOf: last)
            let aperture = try #require(raw.range(of: Data([0x9D, 0x82, 0x05, 0])))
            raw[aperture.lowerBound] = 0
            try raw.write(to: last)
            await model.open(fixture.roll)
            await model.manualRestoreTask?.value
            let frame = try #require(model.roll?.frames.first)
            model.setFlag(true, for: frame)
            model.flagFilter = .flagged
            let selection = model.selected
            let page = model.workspacePage
            let connection = try await allow(service)
            var cursor: AgentValue = .null
            var firstCursor: AgentValue?
            var rows: [AgentObject] = []
            for size in [3, 3, 3] {
                var arguments: AgentObject = ["page_size": .integer(Int64(size))]
                if cursor != .null { arguments["cursor"] = cursor }
                let reply = try await read("list_frames", arguments, service: service, connection: connection)
                #expect(Set(reply.keys) == ["frames", "next_cursor"])
                rows += try objects(reply["frames"])
                cursor = try #require(reply["next_cursor"])
                if firstCursor == nil { firstCursor = cursor }
            }
            #expect(cursor == .null)
            #expect(try rows.map { try agentTestString($0["name"]) } ==
                    (1...8).reversed().map { String(format: "DSC%05d", $0) })
            #expect(rows.map { $0["gap_seconds"] } == [.null] + Array(repeating: .number(5), count: 7))
            #expect(rows.map { $0["flagged"] } == [.bool(true)] + Array(repeating: .bool(false), count: 7))
            let item = try #require(rows.first)
            #expect(Set(item.keys) == [
                "reference", "name", "gap_seconds", "iso", "shutter_seconds", "aperture", "focal_length_mm",
                "pixel_size", "flagged", "edited", "edited_parts", "has_own_stock", "has_develop_receipt", "has_issue",
            ])
            #expect(item["iso"] == .integer(400))
            #expect(item["shutter_seconds"] == .number(1.0 / 250))
            #expect(item["aperture"] == .number(2.8))
            #expect(item["pixel_size"] == .object(["width": .integer(6000), "height": .integer(4000)]))
            #expect(rows.last?["aperture"] == .null)
            #expect(rows.last?["focal_length_mm"] == .null)
            #expect(rows.last?["pixel_size"] == .null)
            #expect(model.selected == selection)
            #expect(model.workspacePage == page)
            #expect(model.flagFilter == .flagged)
            let wire = try wireJSON(["frames": .array(rows.map(AgentValue.object))])
            for marker in [fixture.root.path, "2026:10:21", "camera-device-marker"] {
                #expect(!wire.contains(marker))
            }
            let invalid = await service.dispatch(AgentCall(tool: "list_frames", arguments: ["cursor": .string("recipe-path")]),
                                                 from: connection, stage: .two)
            #expect(invalid?.code == .invalidArguments)
            #expect(invalid?.fields["field"] == .string("cursor"))
            let oversized = await service.dispatch(AgentCall(tool: "list_frames", arguments: ["page_size": .integer(65)]),
                                                   from: connection, stage: .two)
            #expect(oversized?.code == .outOfRange)
            #expect(oversized?.fields["field"] == .string("page_size"))
            #expect(AgentCatalogue.tools(at: .one).allSatisfy { !readToolNames.contains($0.name) })

            await model.open(fixture.roll)
            await model.manualRestoreTask?.value
            let newConnection = try await allow(service)
            let old = try #require(firstCursor)
            let stale = await service.dispatch(AgentCall(tool: "list_frames", arguments: ["cursor": old]),
                                               from: newConnection, stage: .two)
            #expect(stale?.code == .rollChanged)
            #expect(stale?.fields["field"] == .string("cursor"))
        }
    }

    @Test func aPageOfLongNamesReachesTheModelWholeAndTheNextGoesOnFromIt() async throws {
        try await withSession { fixture, model, service in
            model.measureFrame = { _ in .stopped }
            let raw = try Data(contentsOf: fixture.roll.appendingPathComponent("DSC00001.ARW"))
            for index in 0..<100 {
                let name = String(format: "%05d ", index) + String(repeating: "📷", count: 114) + ".ARW"
                try raw.write(to: fixture.roll.appendingPathComponent(name))
            }
            await model.open(fixture.roll)
            await model.manualRestoreTask?.value
            let frames = try #require(model.roll?.frames), connection = try await allow(service)
            var arguments: AgentObject = ["page_size": .integer(64)], names: [AgentValue] = [], pages: [Int] = []
            repeat {
                let reply = try await read("list_frames", arguments, service: service, connection: connection)
                #expect(try agentTestTextBytes(reply) <= AgentCatalogue.resultTextMaximum)
                let rows = try objects(reply["frames"])
                try #require(!rows.isEmpty)
                names += rows.compactMap { $0["name"] }
                pages.append(rows.count)
                arguments["cursor"] = reply["next_cursor"]
            } while arguments["cursor"] != .null
            #expect(names == frames.map { AgentResultBuilder.label($0.name) }, "\(pages)")
        }
    }

    @Test func aFilterListsTheSameRowsAndItsCursorStaysAPlaceInTheRoll() async throws {
        try await withSession { fixture, model, service in
            model.measureFrame = { _ in .stopped }
            await model.open(fixture.roll)
            await model.manualRestoreTask?.value
            let frames = try #require(model.roll?.frames)
            try #require(frames.count >= 7)
            for index in [1, 3, 5] { model.setFlag(true, for: frames[index]) }
            let edit = try agentTestEdit(SourceDigests.read(frames[2].url).sha256, exposure: 1)
            model.setRestoredFrameControls(FrameControls(ratedAt: .oneStopUnder), url: frames[0].url)
            model.manualEdits[frames[2].url] = edit
            model.beginManualGesture(for: frames[4])
            model.manualEdits[frames[4].url] = edit
            defer {
                model.manualGestures[frames[4].url] = nil
                for index in [2, 4] { model.manualEdits[frames[index].url] = nil }
            }
            let connection = try await allow(service)
            @MainActor func list(_ arguments: AgentObject = [:]) async throws -> (rows: [AgentObject], next: AgentValue?) {
                let fields = try await read("list_frames", arguments, service: service, connection: connection)
                return (withoutRevisions(try objects(fields["frames"])), fields["next_cursor"])
            }

            let whole = try await list().rows
            #expect(whole.map { $0["edited"] } == frames.indices.map { .bool([0, 2].contains($0)) })
            for (only, key, value) in [("flagged", "flagged", true), ("unflagged", "flagged", false),
                                       ("edited", "edited", true), ("unedited", "edited", false)] {
                let kept = try await list(["only": .string(only)])
                #expect(kept.rows == whole.filter { $0[key] == .bool(value) } && kept.next == .null, "\(only)")
            }

            for filter in FlagFilter.allCases {
                model.flagFilter = filter
                let selection = model.selected, page = model.workspacePage
                let shown = try await list(["only": .string("shown")]).rows
                #expect(shown.map { $0["name"] } == model.shownFrames.map { .string($0.name) }, "\(filter)")
                #expect(try await list().rows.count == frames.count)
                #expect(model.flagFilter == filter && model.selected == selection && model.workspacePage == page)
            }
            model.flagFilter = .all

            let first = try await list(["only": .string("flagged"), "page_size": .integer(2)])
            #expect(first.rows == [whole[1], whole[3]])
            let cursor = try #require(first.next)
            model.setFlag(false, for: frames[1])
            model.setFlag(true, for: frames[2])
            model.setFlag(true, for: frames[4])
            let rest = try await list(["only": .string("flagged"), "page_size": .integer(2), "cursor": cursor])
            #expect(rest.rows.map { $0["name"] } == [whole[4]["name"], whole[5]["name"]] && rest.next == .null)
            #expect(rest.rows.map { $0["gap_seconds"] } == [whole[4]["gap_seconds"], whole[5]["gap_seconds"]])

            model.setFlag(false, for: frames)
            let none = try await list(["only": .string("flagged")])
            #expect(none.rows.isEmpty && none.next == .null)
            for unknown in [AgentValue.string("all"), .bool(true), .null] {
                let refused = await service.dispatch(AgentCall(tool: "list_frames", arguments: ["only": unknown]),
                                                     from: connection, stage: .two)
                #expect(refused?.code == .invalidArguments && refused?.fields["field"] == .string("only"))
            }
        }
    }

    @Test func getFrameNamesTheFramesAMergedFrameWasMadeFrom() async throws {
        try await withSession { fixture, model, service in
            let raws = ["DSC00003.ARW", "DSC00002.ARW", "DSC00001.ARW"].map(fixture.roll.appendingPathComponent)
            let members = try raws.enumerated().map { index, raw in
                MergeDocument.Member(fileName: raw.lastPathComponent, byteCount: Int64(RecipeStore.byteCount(of: raw)),
                                     captureDate: try ARWFrameInfo.read(from: raw).captureDate,
                                     sha256: try SourceDigests.read(raw).sha256, exposureStops: Double(index - 1),
                                     isIncluded: index != 2)
            }
            try MergeDocument(law: 1, registration: 1, base: 1, members: members).write(to: MergeDocument.url(firstMember: raws[0]))
            await model.open(fixture.roll)
            await model.manualRestoreTask?.value
            try #require(model.roll?.brokenMerges.isEmpty == true)
            let connection = try await allow(service)
            let frames = try objects(try await read("list_frames", service: service, connection: connection)["frames"])
            #expect(frames.map { $0["name"] }.suffix(2) == [.string("DSC00004"), .string("DSC00003-merged")])
            #expect(frames.count == 6)
            for frame in frames {
                let get = try await read("get_frame", ["reference": try #require(frame["reference"])], service: service, connection: connection)
                let merged = frame["name"] == .string("DSC00003-merged")
                #expect(get["merged_from"] == .array(merged ? [.string("DSC00003"), .string("DSC00002")] : []))
            }

            let merged = try #require(model.roll?.frames.first { $0.isMerged })
            let before = try #require(frames.last?["reference"])
            let arrived = await model.replaceFrames([merged.url], with: [merged], selecting: nil)
            #expect(arrived.map(\.name) == ["DSC00003-merged"] && model.roll?.frames.count == 6)
            let stale = await service.dispatch(AgentCall(tool: "get_frame", arguments: ["reference": before]), from: connection, stage: .two)
            #expect(stale?.code == .rollChanged)
        }
    }

    @Test func identicalRawsWithDuplicateNamesKeepTheirOwnReferences() async throws {
        try await withSession { fixture, model, service in
            let first = fixture.duplicateNamesRoll.appendingPathComponent("100MSDCF/DSC00001.ARW")
            let second = fixture.duplicateNamesRoll.appendingPathComponent("101MSDCF/DSC00001.ARW")
            #expect(try Data(contentsOf: first) == Data(contentsOf: second))
            await model.open(fixture.duplicateNamesRoll)
            await model.manualRestoreTask?.value
            let connection = try await allow(service)
            let fields = try await read("list_frames", service: service, connection: connection)
            let frames = try objects(fields["frames"])
            try #require(frames.count == 2)
            #expect(frames.map { $0["name"] } == [.string("DSC00001"), .string("DSC00001")])
            #expect(frames.map { $0["gap_seconds"] } == [.null, .number(0)])
            #expect(frames.map { $0["aperture"] } == [.number(2.8), .number(2.8)])
            #expect(frames.allSatisfy { $0["focal_length_mm"] == .null && $0["pixel_size"] == .null })
            let references = try frames.map { try AgentFrameReference(#require($0["reference"])) }
            #expect(references[0].openingID == references[1].openingID)
            #expect(references[0].frameID != references[1].frameID)
            for reference in references {
                let get = try await read("get_frame", ["reference": reference.value], service: service, connection: connection)
                #expect(withoutRevisions(try #require(get["reference"])) == withoutRevisions(reference.value))
                #expect(get["name"] == .string("DSC00001"))
            }
            print("list_frames duplicate names", try wireJSON(fields))

            let outsideFixture = fixture.roll.appendingPathComponent("DSC00008.ARW")
            try addRawLayout(to: outsideFixture)
            try FileManager.default.removeItem(at: second)
            try FileManager.default.createSymbolicLink(at: second, withDestinationURL: outsideFixture)
            let page = try await read("list_frames", service: service, connection: connection)
            let outsideRow = try #require(objects(page["frames"]).last)
            #expect(outsideRow["pixel_size"] == .null)
            #expect(outsideRow["has_issue"] == .bool(true))
            let outside = await service.dispatch(AgentCall(tool: "get_frame", arguments: ["reference": references[1].value]),
                                                 from: connection, stage: .two)
            #expect(outside?.code == .sourceUnavailable)
            #expect(outside?.fields["reference"] == references[1].value)
        }
    }

    @Test func listsAnUnsavedRemovalAsAnIssueOnOnlyItsFrame() async throws {
        try await withSession { fixture, model, service in
            await model.open(fixture.duplicateNamesRoll)
            model.analysisTask?.cancel()
            await model.analysisTask?.value
            await model.manualRestoreTask?.value
            model.measurementFailures = [:]
            let affected = try #require(model.roll?.frames.first)
            let connection = try await allow(service)
            let before = try await read("list_frames", service: service, connection: connection)
            #expect(try objects(before["frames"]).map { $0["has_issue"] } == [.bool(false), .bool(false)])

            model.maskSeedUnsaved.insert(affected.url)
            #expect(model.manualSaveFailures[affected.url] == nil)
            let after = try await read("list_frames", service: service, connection: connection)
            #expect(try objects(after["frames"]).map { $0["has_issue"] } == [.bool(true), .bool(false)])
        }
    }

    @Test func readsCommittedFrameLookWithItsOwnMonochromeControlsAndMasks() async throws {
        try await withSession { fixture, model, service in
            model.measureFrame = { _ in .stopped }
            let monochrome = MonochromeFilm.stocks
            installAgentTestStocks(monochrome, in: model)
            try await Task.sleep(for: .milliseconds(2_100))
            await model.open(fixture.roll)
            await model.manualRestoreTask?.value
            let frame = try #require(model.roll?.frames.first)
            model.selectStock(try #require(model.installedStocks.firstIndex { $0.id == monochrome[0].id }))
            var controls = model.controls
            controls.monochromeFilter = .yellow
            controls.paperGrade = .hard
            model.controls = controls
            model.setRestoredFrameControls(FrameControls(ratedAt: .oneStopUnder, stock: monochrome[1].id,
                                                         grain: .off, monochromeFilter: .red), url: frame.url)
            let verified = try SourceDigests.shared.digest(of: frame.url)
            try #require(SourceDigests.shared.known(frame.url) != nil)
            let baseline = AutomaticBaseline.original(
                sourceSHA256: verified.sha256, stockID: monochrome[1].id,
                stockDigest: model.stockDigests[model.stockIndex(for: frame)], controls: model.controls(for: frame),
                baseRender: Recipe.Render(settings: DevelopSettings(), grain: .off)
            )
            let curve = try ChannelCurve(points: ChannelCurve.identity.points, regions: CurveRegions(darks: 12))
            let lens = try LensSettings.default.setting(.vignette, to: -24).settingDistortion(isOn: false)
            let pending = Mask(components: [MaskComponent(shape: .smart(SmartSelection(kind: .sky)))])
            let gradient = Mask(isEnabled: false, components: [
                MaskComponent(shape: .linear(.init(full: MaskPoint(x: 0, y: 0), zero: MaskPoint(x: 0.5, y: 0.5)))),
            ])
            let values = try ManualAdjustments(exposureEV: 1.25, curves: ToneCurves(tone: curve),
                                               masks: MaskSet(masks: [pending, gradient]),
                                               presence: Presence([.texture: -3]), lens: lens)
            let label = "Sky\n" + String(repeating: "a", count: 150)
            let notes = MaskNotes(names: [pending.id.uuidString: label])
            let edit = ManualEdit(adjustments: values, baseline: baseline, maskNotes: notes)
            model.manualEdits[frame.url] = edit
            model.beginManualGesture(for: frame)
            var duringGesture = edit
            duringGesture.adjustments = try values.setting(.exposure, to: 2)
            model.manualEdits[frame.url] = duringGesture
            let aim = PrintAim(level: 0.75, cast: SIMD3(0.25, 0, -0.25), burn: -0.5, dodge: 0.25)
            model.printAims[frame.url] = aim
            model.decidedAims[frame.url] = aim
            model.measurementFailures[frame.url] = nil

            let connection = try await allow(service)
            let list = try await read("list_frames", service: service, connection: connection)
            let item = try #require(objects(list["frames"]).first)
            #expect(item["has_own_stock"] == .bool(true))
            #expect(item["edited"] == .bool(true))
            #expect(item["has_develop_receipt"] == .bool(false))
            var reference = try AgentFrameReference(#require(item["reference"]))
            #expect(reference.revision != nil)
            reference.revision = String(repeating: "0", count: 64)
            let fields = try await read("get_frame", ["reference": reference.value], service: service, connection: connection)
            print("get_frame edited monochrome", try wireJSON(fields))
            #expect(Set(fields.keys) == [
                "reference", "name", "look", "auto", "starting_point", "light", "presence", "balance", "curves", "lens", "geometry",
                "output_dimensions", "masks", "can_adjust", "merged_from",
            ])
            #expect(fields["merged_from"] == .array([]))
            #expect(fields["reference"] == item["reference"])
            #expect(fields["can_adjust"] == .bool(false))
            #expect(try agentTestObject(fields["auto"])["state"] == .string("settled"))
            #expect(try agentTestObject(agentTestObject(fields["auto"])["aim"])["level_stops"] == .number(0.75))
            #expect(try agentTestObject(fields["starting_point"])["kind"] == .string("original"))
            #expect(try agentTestObject(fields["starting_point"])["pinned"] == .bool(true))
            let look = try agentTestObject(fields["look"])
            #expect(try agentTestObject(look["stock"])["id"] == .string(monochrome[1].id))
            #expect(try agentTestObject(look["stock"])["source"] == .string("frame"))
            #expect(look["rated_at_stops"] == .object(["source": .string("frame"), "value": .integer(-1)]))
            #expect(look["lab_balance"] == .object(["source": .string("roll"), "value": .string("auto")]))
            #expect(look["grain"] == .object(["source": .string("frame"), "value": .string("off")]))
            #expect(try agentTestObject(look["halation"])["source"] == .string("roll"))
            #expect(look["monochrome_filter"] == .object(["source": .string("frame"), "value": .string("red")]))
            #expect(look["paper_grade"] == .object(["source": .string("roll"), "value": .integer(4)]))
            #expect(try agentTestObject(fields["light"])["exposure"] == .number(1.25))
            #expect(try agentTestObject(fields["presence"])["texture"] == .number(-3))
            let tone = try agentTestObject(agentTestObject(fields["curves"])["tone"])
            #expect(try agentTestObject(tone["regions"])["darks"] == .number(12))
            #expect(try agentTestObject(fields["lens"])["vignette"] == .number(-24))
            #expect(try agentTestObject(fields["lens"])["distortion_enabled"] == .bool(false))
            let masks = try objects(fields["masks"])
            #expect(masks.map { $0["state"] } == [.string("pending"), .string("ready")])
            #expect(masks.map { $0["id"] } == [.string(pending.id.uuidString), .string(gradient.id.uuidString)])
            #expect(masks.first?["name"] == .string("Sky " + String(repeating: "a", count: 116)))
            #expect(masks.last?["enabled"] == .bool(false))
            #expect(model.manualEdits[frame.url] == duringGesture)
            model.manualGestures[frame.url] = nil
            model.manualEdits[frame.url] = nil
        }
    }

    @Test func listsCurrentStockRevisionsAndKeepsFullIDs() async throws {
        try await withSession { fixture, model, service in
            let id = "user-" + String(repeating: "s", count: 160)
            let store = try #require(model.userStockStore)
            try store.install(stock(id, midGray: 0.18))
            _ = model.reloadUserStocks()
            let monochrome = MonochromeFilm.stocks
            installAgentTestStocks(monochrome, in: model)
            await model.open(fixture.roll)
            let rollConnection = try await allow(service)
            let before = try await read("list_stocks", service: service, connection: rollConnection)
            await model.open(fixture.duplicateNamesRoll)
            let connection = try await allow(service)
            #expect(try await read("list_stocks", service: service, connection: connection) == before)
            let original = try #require(objects(before["stocks"]).first { $0["id"] == .string(id) })
            #expect(Set(original.keys) == ["id", "revision", "name", "origin", "monochrome", "box_speed", "has_halation"])
            #expect(original["origin"] == .string("user_imported"))
            #expect(original["has_halation"] == .bool(true))
            #expect(try objects(before["stocks"]).contains { $0["monochrome"] == .bool(true) && $0["origin"] == .string("bundled") })
            print("list_stocks custom and monochrome", try wireJSON(before))

            try store.delete(id: id)
            _ = model.reloadUserStocks()
            let deleted = try await read("list_stocks", service: service, connection: connection)
            #expect(try !objects(deleted["stocks"]).contains { $0["id"] == .string(id) })
            try store.install(stock(id, midGray: 0.25))
            _ = model.reloadUserStocks()
            let after = try await read("list_stocks", service: service, connection: connection)
            let replaced = try #require(objects(after["stocks"]).first { $0["id"] == .string(id) })
            #expect(replaced["name"] == original["name"])
            #expect(replaced["revision"] != original["revision"])
            #expect(try await read("list_stocks", service: service, connection: connection) == after)
        }
    }

    @Test func listsPresetPartsAndBaseStockAcrossBothRolls() async throws {
        try await withSession { fixture, model, service in
            let missingID = "user-" + String(repeating: "z", count: 140)
            let installed = UserPreset(name: "Installed", includedParts: [.light, .filmControls, .stock], baseStockID: "toy")
            let missing = UserPreset(name: "Missing", includedParts: [.stock], baseStockID: missingID)
            let none = UserPreset(name: "No stock", includedParts: [.presence, .curves], baseStockID: missingID)
            for preset in [installed, missing, none] { _ = try model.presetStore.save(preset) }
            var first: AgentObject?
            for folder in [fixture.roll, fixture.duplicateNamesRoll] {
                await model.open(folder)
                let connection = try await allow(service)
                let fields = try await read("list_presets", service: service, connection: connection)
                if let first {
                    #expect(fields == first)
                } else {
                    first = fields
                    print("list_presets base stock states", try wireJSON(fields))
                }
                let presets = try objects(fields["presets"])
                #expect(presets.count == 3)
                for (preset, id, state, parts) in [
                    (installed, AgentValue.string("toy"), "installed", ["light", "film_controls", "stock"]),
                    (missing, .string(missingID), "missing", ["stock"]),
                    (none, .null, "not_needed", ["presence", "curves"]),
                ] {
                    let row = try #require(presets.first { $0["id"] == .string(preset.id.uuidString) })
                    #expect(Set(row.keys) == ["id", "revision", "name", "parts", "base_stock"])
                    #expect(row["name"] == .string(preset.name))
                    #expect(row["parts"] == .array(parts.map(AgentValue.string)))
                    #expect(row["base_stock"] == .object(["id": id, "state": .string(state)]))
                }
                var revised = missing
                revised.name = "Revised"
                _ = try model.presetStore.save(revised)
                let update = try await read("list_presets", service: service, connection: connection)
                let old = try #require(presets.first { $0["id"] == .string(missing.id.uuidString) })
                let new = try #require(objects(update["presets"]).first { $0["id"] == .string(missing.id.uuidString) })
                #expect(old["revision"] != new["revision"])
                _ = try model.presetStore.save(missing)
            }
        }
    }

    /// Argent keeps no digest of a raw it reads within two seconds of the raw's last change, as in a roll opened right after an import.
    @Test(arguments: ["list_frames", "get_frame", "review_frames"])
    func aReadGivesTheRevisionOfARawArgentHasNoDigestOf(_ tool: String) async throws {
        try await withSession { fixture, model, service in
            model.measureFrame = { _ in .stopped }
            await model.open(fixture.roll)
            await model.manualRestoreTask?.value
            let frames = try #require(model.roll?.frames)
            try await settleWithoutDigests(frames)
            let outside = fixture.root.appendingPathComponent("outside.ARW")
            try FileManager.default.moveItem(at: frames[0].url, to: outside)
            try FileManager.default.createSymbolicLink(at: frames[0].url, withDestinationURL: outside)
            let connection = try await allow(service)
            let before = try frames.map { try #require(service.state.references.reference(for: $0, in: model)) }
            try #require(before.allSatisfy { $0.revision == nil })

            var rows: [AgentObject] = []
            if tool == "get_frame" {
                for reference in before.dropFirst() {
                    rows.append(try await read(tool, ["reference": reference.value], service: service, connection: connection))
                }
            } else {
                let fields = try await read(tool, service: service, connection: connection)
                rows = try objects(fields["frames"])
                try #require(rows.count == frames.count)
                #expect(try AgentFrameReference(#require(rows.removeFirst()["reference"])) == before[0])
            }
            for (row, frame) in zip(rows, frames.dropFirst()) {
                let reference = try AgentFrameReference(#require(row["reference"]))
                #expect(reference.revision != nil && reference == service.state.references.reference(for: frame, in: model))
                #expect(try service.state.references.resolve(reference, in: model, forWrite: true) == frame)
            }
            #expect(rows.count == frames.count - 1 && SourceDigests.shared.known(outside) == nil, "a raw outside the roll is not read")
        }
    }

    @Test func rawsAreReadTwoAtATimeAndNoneAfterTheDeadline() async throws {
        try await withSession { fixture, model, service in
            let (frames, context) = try await rollWithoutDigests(fixture, model, service)
            let references = service.state.references, reads = Reads()
            // The first three raws are read at once, and any other takes longer than the call may.
            let quick = frames.prefix(3).map(\.url)
            try await AgentFrameLook.fillRevisions(of: frames, until: .now + .seconds(1), in: context) { raw, deadline in
                try await reads.read(raw, until: deadline, for: quick.contains(raw) ? .zero : .seconds(5))
            }
            // Two that start together may begin in either order.
            #expect(await Set(reads.raws) == Set(frames.prefix(5).map(\.url)))
            #expect(await reads.mostAtOnce == 2)
            #expect(frames.map { references.revision(of: $0, in: model) != nil } == frames.indices.map { $0 < 3 })

            try await AgentFrameLook.fillRevisions(of: frames, until: .now + .seconds(5), in: context) { raw, deadline in
                try await reads.read(raw, until: deadline)
            }
            #expect(await reads.raws.count == 5 + frames.count - 3, "a raw already read is not read again")
            #expect(frames.allSatisfy { references.revision(of: $0, in: model) != nil })
        }
    }

    @Test func callsThatOverlapReadARawOnceAndTwoRawsAtATimeBetweenThem() async throws {
        try await withSession { fixture, model, service in
            let (frames, context) = try await rollWithoutDigests(fixture, model, service)
            let references = service.state.references, reads = Reads()
            func fill(_ frames: some Sequence<Frame>, for time: Duration = .seconds(5), reading: Duration = .milliseconds(30)) -> Task<Void, Error> {
                let frames = Array(frames), deadline = ContinuousClock.now + time
                return Task {
                    try await AgentFrameLook.fillRevisions(of: frames, until: deadline, in: context) { raw, deadline in
                        try await reads.read(raw, until: deadline, for: reading)
                    }
                }
            }
            let overlapping = [fill(frames.prefix(5)), fill(frames.prefix(5)), fill(frames[3..<6])]
            for call in overlapping { try await call.value }
            #expect(await reads.raws.count == 6)
            #expect(await reads.mostAtOnce == 2)
            #expect(frames.map { references.revision(of: $0, in: model) != nil } == frames.indices.map { $0 < 6 })

            // A call waits for another's read no longer than it may, and takes over a read that was given up.
            let last = frames[7], reading = fill([last], reading: .seconds(5))
            while await reads.running == 0 { try await Task.sleep(for: .milliseconds(1)) }
            let short = fill([last], for: .milliseconds(30)), patient = fill([last])
            try await short.value
            #expect(await reads.running == 1)
            #expect(references.revision(of: last, in: model) == nil)
            reading.cancel()
            try await patient.value
            #expect(await Array(reads.raws.dropFirst(6)) == [last.url, last.url])
            #expect(references.revision(of: last, in: model) != nil)
        }
    }

    @Test func oneCallAtATimeReadsARawHoweverCallsComeAndGiveUp() async throws {
        let raws = AgentRawReads(), reads = Reads(), raw = URL(filePath: "/missing.ARW")
        await withTaskGroup { group in
            for call in 0..<400 {
                let patience: Duration = call % 20 == 0 ? .seconds(5) : .milliseconds(call % 11)
                group.addTask {
                    try? await Task.sleep(for: .milliseconds(call % 80))
                    _ = try? await raws.verify(raw, deadline: .now + patience) { try await reads.read($0, until: $1, for: .milliseconds(call % 3)) }
                }
            }
        }
        #expect(await reads.mostAtOnce == 1)
    }

    @Test func aCallGivenUpWhileItsRawIsLookedUpReadsNothing() async throws {
        let raws = AgentRawReads(), reads = Reads()
        func verify(until deadline: ContinuousClock.Instant) async throws {
            _ = try await raws.verify(URL(filePath: "/missing.ARW"), deadline: deadline) { try await reads.read($0, until: $1) }
        }
        await #expect(throws: AgentCode.timedOut) { try await verify(until: .now) }
        let cancelled = Task { try await verify(until: .now + .seconds(5)) }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(await reads.raws.isEmpty)
    }

    @Test func readsSavedFrameStateOnlyAfterRestore() async throws {
        try await withSession { fixture, model, service in
            model.measureFrame = { _ in .stopped }
            await model.open(fixture.roll)
            await model.manualRestoreTask?.value
            let roll = try #require(model.roll)
            let frame = try #require(roll.frames.first)
            let stock = try #require(model.stock(for: frame))
            let raw = try SourceDigests.shared.digest(of: frame.url)
            let baseline = AutomaticBaseline.original(sourceSHA256: raw.sha256, stockID: stock.id,
                stockDigest: stock.digest, controls: model.controls(for: frame),
                baseRender: Recipe.Render(settings: DevelopSettings(), grain: .off))
            model.manualEdits[frame.url] = ManualEdit(adjustments: try ManualAdjustments(exposureEV: 1.25), baseline: baseline)
            model.saveManualFrame(frame)
            try await model.flushManualSaves()
            let preset = UserPreset(name: "Fixture light", includedParts: [.light])
            try model.presetStore.save(preset)

            model.clearManualSession()
            model.isRestoringManual = true
            let release = AsyncStream<Void>.makeStream()
            let restore = Task {
                for await _ in release.stream {
                    model.restoreManualSession(roll)
                    await model.manualRestoreTask?.value
                }
            }
            model.manualRestoreTask = restore
            defer {
                release.continuation.finish()
                model.isRestoringManual = false
            }
            let connection = try await allow(service)
            let reference = try #require(service.state.references.reference(for: frame, in: model))
            let status = await service.dispatch(AgentCall(tool: "status"), from: connection, stage: .two)
            #expect(status?.fields["busy"] == .string("restoring"))
            let earlyList = try #require(await service.dispatch(AgentCall(tool: "list_frames"), from: connection, stage: .two))
            #expect(earlyList.code == .notReady)
            let get = AgentCall(tool: "get_frame", arguments: ["reference": reference.value])
            let earlyGet = try #require(await service.dispatch(get, from: connection, stage: .two))
            #expect(earlyGet.code == .notReady)
            let stocks = try await read("list_stocks", service: service, connection: connection)
            #expect(try objects(stocks["stocks"]).contains { $0["id"] == .string(stock.id) })
            let presets = try await read("list_presets", service: service, connection: connection)
            #expect(try objects(presets["presets"]).map { $0["name"] } == [.string(preset.name)])

            release.continuation.yield(())
            release.continuation.finish()
            await restore.value
            let settled = try await read("list_frames", service: service, connection: connection)
            let settledRow = try #require(objects(settled["frames"]).first)
            let settledReference = try AgentFrameReference(#require(settledRow["reference"]))
            #expect(settledReference.openingID == reference.openingID)
            #expect(settledReference.frameID == reference.frameID)
            #expect(settledRow["edited"] == .bool(true))
            let fields = try await read(get.tool, get.arguments, service: service, connection: connection)
            #expect(try agentTestObject(fields["light"])["exposure"] == .number(1.25))
            let startingPoint = try agentTestObject(fields["starting_point"])
            #expect(startingPoint["kind"] == .string("original"))
            #expect(startingPoint["pinned"] == .bool(true))
        }
    }

    @Test func getFrameKeepsValidMissingStockIDsAndSuppressesInvalidRecipeIDs() async throws {
        try await withSession { fixture, model, service in
            await model.open(fixture.roll)
            await model.manualRestoreTask?.value
            let stock = try #require(model.currentStock)
            let validID = "user-" + String(repeating: "z", count: 140)
            let entries: [(String, AgentValue)] = [
                (validID, .string(validID)),
                ("user-/private/tmp/p13-recipe-stock-marker", .null),
                ("", .null),
            ]
            let frames = try #require(model.roll?.frames)
            for (frame, (id, _)) in zip(frames, entries) {
                var recipe = try Recipe.make(frame: frame, byteCount: RecipeStore.byteCount(of: frame.url),
                    stock: stock, stockDigest: stock.digest, roll: model.controls, own: FrameControls(stock: id), rollStock: stock.id)
                recipe.stock.id = id
                recipe.stock.displayName = id
                try RecipeStore.write(recipe, for: frame, library: fixture.library)
            }

            await model.open(fixture.roll)
            await model.manualRestoreTask?.value
            let connection = try await allow(service)
            let list = try await read("list_frames", service: service, connection: connection)
            let rows = try objects(list["frames"])
            try #require(rows.count >= entries.count)
            for (row, (_, expectedID)) in zip(rows, entries) {
                #expect(row["has_own_stock"] == .bool(true))
                let reference = try #require(row["reference"])
                let fields = try await read("get_frame", ["reference": reference], service: service, connection: connection)
                let look = try agentTestObject(agentTestObject(fields["look"])["stock"])
                #expect(look["source"] == .string("frame"))
                #expect(look["installed"] == .bool(false))
                #expect(look["id"] == expectedID)
                if expectedID == .null { #expect(look["name"] == .null) }
                #expect(look["rendered_id"] == .string(stock.id))
                #expect(try !wireJSON(fields).contains("p13-recipe-stock-marker"))
            }
        }
    }

    @Test(arguments: ["", "user-/private/tmp/p13-preset-stock-marker"])
    func listsInvalidImportedPresetStockAsMissing(_ id: String) async throws {
        try await withSession { fixture, model, service in
            await model.open(fixture.roll)
            await model.manualRestoreTask?.value
            let connection = try await allow(service)
            let clean = UserPreset(name: "Valid light", includedParts: [.light])
            try model.presetStore.save(clean)
            let before = try await read("list_presets", service: service, connection: connection)
            let cleanRow = try #require(objects(before["presets"]).first)

            let imported = UserPreset(name: "Imported stock", includedParts: [.stock], baseStockID: id)
            let source = fixture.root.appendingPathComponent("Imported.argentpreset")
            try JSONEncoder().encode(imported).write(to: source)
            try #require(model.openPresets([source]))
            #expect(try model.presetStore.load(id: imported.id).baseStockID == id)

            let fields = try await read("list_presets", service: service, connection: connection)
            let rows = try objects(fields["presets"])
            #expect(rows.count == 2 && rows.contains(cleanRow))
            let row = try #require(rows.first { $0["id"] == .string(imported.id.uuidString) })
            #expect(row["base_stock"] == .object(["id": .null, "state": .string("missing")]))
            #expect(try !wireJSON(fields).contains("p13-preset-stock-marker"))
        }
    }

    @Test func catalogueExamplesCoverEachReadTool() throws {
        for stage in [AgentStage.two, .three] {
            let tools = AgentCatalogue.tools(at: stage).filter { readToolNames.contains($0.name) }
            #expect(Set(tools.map(\.name)) == readToolNames)
            for tool in tools {
                let example = try MCPValidation.fixtureExample(for: tool, at: stage)
                #expect(!example.result.isEmpty)
            }
        }
    }

    private let readToolNames: Set<String> = ["list_frames", "get_frame", "review_frames", "list_stocks", "list_presets"]

    private func withSession(_ body: (AgentFixtureRoll, RollModel, AgentService) async throws -> Void) async throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let container = try agentTestContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let model = agentFixtureModel(fixture)
        let service = AgentService(container: container)
        service.start(for: model)
        do {
            try service.setEnabled(true)
            try await body(fixture, model, service)
        } catch {
            await service.stop()
            throw error
        }
        await service.stop()
    }

    /// Reads raws as `fillRevisions` has them read, and records which.
    private actor Reads {
        private(set) var raws: [URL] = []
        private(set) var mostAtOnce = 0
        private(set) var running = 0

        func read(_ raw: URL, until deadline: ContinuousClock.Instant, for time: Duration = .zero) async throws -> SourceDigests.Verified {
            raws.append(raw)
            running += 1
            defer { running -= 1 }
            mostAtOnce = max(mostAtOnce, running)
            try await Task.sleep(until: min(deadline, .now + time), clock: .continuous)
            return try await AgentFrameLook.verify(raw, deadline: deadline)
        }
    }

    /// The fixture's roll as it is after an import, with a call that may read it.
    private func rollWithoutDigests(_ fixture: AgentFixtureRoll, _ model: RollModel,
                                    _ service: AgentService) async throws -> ([Frame], AgentToolContext) {
        model.measureFrame = { _ in .stopped }
        await model.open(fixture.roll)
        await model.manualRestoreTask?.value
        let frames = try #require(model.roll?.frames)
        try await settleWithoutDigests(frames)
        let opening = try #require(service.state.references.synchronize(with: model))
        return (frames, AgentToolContext(model: model, state: service.state, connectionID: UUID(), openingID: opening, stage: .two,
                                         deadline: .now + .seconds(20), checkAccess: { _ throws(AgentCode) in }, reportProgress: { _, _ in }))
    }

    /// Leaves raws as Argent has them after a roll was opened right after an import: two seconds without a change, and no digest kept.
    private func settleWithoutDigests(_ frames: [Frame]) async throws {
        for _ in 0..<5 {
            // On a busy Mac the roll may open more than two seconds after its raws were written, and Argent keeps what it reads of them then.
            for frame in frames where SourceDigests.shared.known(frame.url) != nil {
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: frame.url.path)
            }
            try await Task.sleep(for: .milliseconds(2_100))
            if frames.allSatisfy({ SourceDigests.shared.known($0.url) == nil }) { return }
        }
    }

    private func allow(_ service: AgentService) async throws -> UUID {
        let connection = service.state.connect(hostName: "read-test")
        let question = await service.dispatch(AgentCall(tool: "status"), from: connection, stage: .two)
        try #require(question?.code == .waitingForPerson)
        let opening = try #require(service.state.openingID)
        try #require(service.allow(connection, opening: opening, changeEdits: false, seePreviews: false))
        return connection
    }

    private func read(_ tool: String, _ arguments: AgentObject = [:], service: AgentService,
                      connection: UUID) async throws -> AgentObject {
        let result = try #require(await service.dispatch(AgentCall(tool: tool, arguments: arguments),
                                                        from: connection, stage: .two))
        try #require(result.code == nil)
        #expect(result.pictures.isEmpty)
        let descriptor = try #require(AgentCatalogue.tools(at: .two).first { $0.name == tool })
        #expect(descriptor.readOnly)
        #expect(MCPValidation.validatesToolOutput(result.fields, against: descriptor.outputSchema.json(at: .two)))
        return result.fields
    }

    private func objects(_ value: AgentValue?) throws -> [AgentObject] {
        guard case .array(let items) = value else { throw AgentCode.invalidArguments }
        return try items.map { try agentTestObject($0) }
    }

    private func wireJSON(_ value: AgentObject) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private func stock(_ id: String, midGray: Float) -> Stock {
        Stock(id: id, displayName: "Custom Test", status: "synthetic", boxSpeed: 200, densityRange: 2.5,
              negative: LUT3D.identity(size: 2, encoding: LogEncoding(midGray: midGray)),
              print: LUT3D.identity(size: 2), halation: Stock.Halation(strength: 0.1, greenShare: 0.2, radiusMicrometres: 10),
              origin: .userImported)
    }

    private func addRawLayout(to url: URL) throws {
        func u16(_ value: UInt16) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        func u32(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        func entry(_ tag: UInt16, _ type: UInt16, _ value: UInt32, count: UInt32 = 1) -> Data {
            u16(tag) + u16(type) + u32(count) + u32(value)
        }
        var raw = try Data(contentsOf: url)
        let oldExifPointer = raw.subdata(in: 18..<22)
        let deviceOffset = UInt32(raw.count)
        let device = Data("camera-device-marker\0".utf8)
        raw += device
        let rawIFD = UInt32(raw.count)
        raw += u16(4) + entry(0x0100, 4, 6000) + entry(0x0101, 4, 4000)
        raw += entry(0x0103, 3, 1) + entry(0x0106, 3, 32803) + u32(0)
        let mainIFD = UInt32(raw.count)
        raw += u16(3) + entry(0x0110, 2, deviceOffset, count: UInt32(device.count))
        raw += entry(0x014A, 4, rawIFD) + u16(0x8769) + u16(4) + u32(1) + oldExifPointer + u32(0)
        raw.replaceSubrange(4..<8, with: u32(mainIFD))
        try raw.write(to: url)
    }
}

@MainActor
func installAgentTestStocks(_ added: [Stock], in model: RollModel) {
    let stocks = model.installedStocks + added
    model.films?.reloadStocks(stocks)
    model.stockDigests = stocks.map(\.digest)
    model.stockNames = stocks.map(\.displayName)
    model.stockAfterLines = stocks.map(\.afterLine)
    model.stockVersion += 1
}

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
@Suite(.serialized, .timeLimit(.minutes(1)))
struct AgentViewFrameTests {
    @MainActor private struct Fixture {
        let files: AgentFixtureRoll
        let model: RollModel
        let state = AgentState()
        let frame: Frame
        let stamp: SourceStamp
        let opening: UUID
        let reference: AgentFrameReference

        init(raw: URL? = nil) async throws {
            files = try AgentFixtureRoll.make()
            do {
                let folder = raw == nil ? files.roll : files.root.appendingPathComponent("CC0")
                if let raw {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                    try FileManager.default.copyItem(at: raw, to: folder.appendingPathComponent(raw.lastPathComponent))
                    try await Task.sleep(for: .milliseconds(2100))
                }
                model = agentFixtureModel(files)
                await model.open(folder)
                await model.manualRestoreTask?.value
                model.showFrame()
                frame = try #require(model.shownFrame)
                let verified = try SourceDigests.read(frame.url)
                stamp = verified.source
                if raw == nil { model.manualReadySources[frame.url] = verified }
                opening = try #require(state.references.synchronize(with: model))
                reference = try #require(state.references.reference(for: frame, in: model))
            } catch {
                try? files.remove()
                throw error
            }
        }

        func remove() { try? files.remove() }

        func context(stage: AgentStage = .one, previews: Bool = true,
                     connectionID: UUID = UUID(),
                     deadline: ContinuousClock.Instant = ContinuousClock.now.advanced(by: .seconds(20))) -> AgentToolContext {
            AgentToolContext(model: model, state: state, connectionID: connectionID, openingID: opening,
                             stage: stage, deadline: deadline, checkAccess: { access throws(AgentCode) in
                                 if case .previews = access, !previews { throw .previewsNotAllowed }
                             }, reportProgress: { _, _ in })
        }

        func render(_ request: OffWindowPreviews.Request) throws -> AgentFrameLook.Rendered {
            let image = try AgentViewFrameTests.picture(width: request.pixels, height: request.pixels / 2)
            let printLimits = PrintLimits(white: SIMD3(repeating: 240), black: SIMD3(repeating: 8))
            return .init(image: image, source: stamp, limits: request.printLimits ? printLimits : nil)
        }

        func run(_ arguments: AgentObject = [:], stage: AgentStage = .one, previews: Bool = true,
                 limits: AgentFrameView.Limits = .init(), render: AgentFrameLook.Render? = nil) async throws -> AgentToolResult {
            let handler = AgentFrameView.handler(limits: limits, render: render ?? { _, request in try self.render(request) })
            do {
                let result = try await handler.run(.init(tool: "view_frame", arguments: arguments), context(stage: stage, previews: previews))
                let descriptor = try #require(AgentCatalogue.tools(at: stage).first { $0.name == "view_frame" })
                return AgentResultBuilder.build(result, for: descriptor, stage: stage)
            } catch let code as AgentCode {
                return AgentResultBuilder.error(code)
            }
        }
    }

    @Test func namesEachPictureAndReturnsAnSRGBJPEGAndMeasurements() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let model = fixture.model
        let stock = try #require(model.stock(for: fixture.frame))
        let digest = try #require(model.stockDigests.first)
        let baseline = AutomaticBaseline(sourceSHA256: "fixture", stockID: stock.id, stockDigest: digest,
                                         controls: model.controls(for: fixture.frame), aim: PrintAim(),
                                         analysisVersion: "fixture",
                                         baseRender: Recipe.Render(settings: DevelopSettings(), grain: .off), origin: .original)
        let lens = LensSettings.default.settingDistortion(isOn: false)
        let adjustments = try ManualAdjustments(exposureEV: 1, lens: lens)
        model.manualEdits[fixture.frame.url] = ManualEdit(adjustments: adjustments, baseline: baseline)
        for name in AgentFramePicture.allCases {
            let result = try await fixture.run(["picture": .string(name.rawValue), "channel_percentiles": .bool(true)]) { _, request in
                #expect(request.space == .sRGB)
                #expect(request.pixels == 1024)
                switch (name, request.picture) {
                case (.edited, .film(_, let settings, _)):
                    #expect(settings.manual.adjustments.exposureEV == 1)
                    #expect(settings.lens == lens)
                case (.startingPoint, .film(_, let settings, _)):
                    #expect(settings.manual.adjustments.exposureEV == 0)
                    #expect(settings.lens == lens)
                case (.neutral, .neutral(let settings)):
                    #expect(settings == lens)
                default: Issue.record("Wrong renderer for \(name)")
                }
                return try fixture.render(request)
            }
            #expect(result.code == nil)
            #expect(result.fields["picture"] == .string(name.rawValue))
            #expect(result.fields["starting_point"] == (name == .startingPoint ? .string("original") : nil))
            let measurements = try agentTestObject(result.fields["measurements"])
            #expect(measurements["ends"] == .string(name == .neutral ? "display" : "print"))
            #expect(measurements["channel_percentiles"] != nil)
            #expect(measurements["sample_count"] == .integer(256 * 128))
            try #require(result.pictures.count == 1)
            let jpeg = try #require(result.pictures.first)
            let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
            let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect(image.width == 1024 && image.height == 512)
            #expect(image.colorSpace?.name == CGColorSpace.sRGB)
            let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
            for key in [kCGImagePropertyExifDictionary, kCGImagePropertyGPSDictionary, kCGImagePropertyIPTCDictionary] {
                #expect(properties[key as String] == nil)
            }
        }
    }

    @Test func refusesPixelsAtAdmissionAndReturnsMeasurementsWithTheSameGrant() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let denied = try await fixture.run(previews: false) { _, _ in
            Issue.record("An unauthorized picture reached the renderer")
            throw AgentCode.internalError
        }
        #expect(denied.code == .previewsNotAllowed)
        #expect(denied.pictures.isEmpty)
        let allowed = try await fixture.run(["measurements_only": .bool(true)], previews: false)
        #expect(allowed.code == nil)
        #expect(allowed.pictures.isEmpty)
        #expect(try agentTestObject(allowed.fields["measurements"])["channel_percentiles"] == nil)
    }

    @Test func stageOneViewsOnlyTheFrameStatusShows() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let state = fixture.state
        state.openingID = fixture.opening
        let connection = state.connect(hostName: nil)
        #expect(throws: AgentCode.waitingForPerson) { try state.admit(connection, opening: fixture.opening) }
        try #require(state.allow(connection, opening: fixture.opening, changeEdits: false, seePreviews: true))
        let context = fixture.context(connectionID: connection)
        let views: [(AgentObject, AgentCode)] = [
            ([:], .noFrameOpen), (["reference": fixture.reference.value], .frameNotOpen),
            (["measurements_only": .bool(true)], .noFrameOpen),
        ]

        for page: WorkspacePage in [.roll, .settings, .develop, .rolls, .roll] {
            fixture.model.showWorkspacePage(page)
            #expect(fixture.model.workspacePage == page)
            let status = try await AgentToolHandler.status.run(.init(tool: "status"), context)
            #expect(status.code == nil)
            let open = status.fields["open_frame"]
            if page == .roll {
                #expect(try agentTestObject(open)["reference"] == fixture.reference.value)
            } else {
                #expect(open == .null)
            }
            for (arguments, hiddenCode) in views {
                let view = try await fixture.run(arguments.merging(["long_side_px": .integer(32)]) { first, _ in first })
                if page == .roll {
                    #expect(view.code == nil)
                    #expect(view.fields["reference"] == fixture.reference.value)
                    #expect(view.pictures.count == (arguments["measurements_only"] == .bool(true) ? 0 : 1))
                } else {
                    #expect(view.code == hiddenCode)
                    #expect(view.pictures.isEmpty)
                    #expect(view.fields["measurements"] == nil)
                }
            }
        }
    }

    @Test func aCloserLookRequiresTheRevisionItWasFramedOn() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let old = fixture.reference
        let raw = try SourceDigests.read(fixture.frame.url)
        fixture.model.manualEdits[fixture.frame.url] = try agentTestEdit(raw.sha256, exposure: 1)
        let current = try #require(fixture.state.references.reference(for: fixture.frame, in: fixture.model))
        #expect(old.revision != nil && current.revision != nil && old.revision != current.revision)
        var arguments: AgentObject = ["reference": old.value, "picture": .string("neutral"), "long_side_px": .integer(64)]
        let whole = try await fixture.run(arguments, stage: .two)
        #expect(whole.code == nil && whole.pictures.count == 1)
        #expect(whole.fields["reference"] == current.value)

        arguments["crop"] = AgentFrameLook.rectangle(CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        let stale = try await fixture.run(arguments, stage: .two)
        #expect(stale.code == .editChanged && stale.pictures.isEmpty)
        #expect(stale.fields["reference"] == current.value)
        #expect(stale.fields["next"] == .string("View the frame again, then repeat the closer look."))

        for reference in [current, .init(openingID: current.openingID, frameID: current.frameID, revision: nil)] {
            arguments["reference"] = reference.value
            let closer = try await fixture.run(arguments, stage: .two)
            #expect(closer.code == nil && closer.pictures.count == 1)
        }
    }

    @Test(arguments: ["view_roll", "compare_frames"])
    func keepsByteLimitsForOtherViewTools(_ name: String) throws {
        let tool = try #require(AgentCatalogue.tools(at: .two).first { $0.name == name })
        for field in ["picture_bytes", "text_bytes"] {
            let reply = AgentToolResult(fields: ["field": .string(field), "limit": .integer(256)], code: .tooLarge)
            let result = AgentResultBuilder.build(reply, for: tool, stage: .two)
            #expect(result.fields["field"] == .string(field))
            #expect(result.fields["limit"] == .integer(256))
        }
        for (code, limit) in [(AgentCode.tooLarge, Int64(0)), (.outOfRange, 256)] {
            let reply = AgentToolResult(fields: ["field": .string("picture_bytes"), "limit": .integer(limit)], code: code)
            let result = AgentResultBuilder.build(reply, for: tool, stage: .two)
            #expect(result.fields["field"] == nil)
            #expect(result.fields["limit"] == nil)
        }
    }

    @Test func mapsRenderFailuresAndNamesTheIndependentByteLimits() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        for (failure, code): (OffWindowPreviews.Failure, AgentCode) in [
            (.developing, .developing), (.sourceChanged, .sourceUnavailable), (.busy, .appBusy),
            (.unavailable, .previewUnavailable),
        ] {
            let result = try await fixture.run { _, _ in throw failure }
            #expect(result.code == code)
            #expect(result.pictures.isEmpty)
        }
        let small = ["long_side_px": AgentValue.integer(16)]
        let jpeg = try await fixture.run(small, limits: .init(pictureBytes: 1))
        #expect(jpeg.code == .tooLarge)
        #expect(jpeg.fields["field"] == .string("picture_bytes") && jpeg.fields["limit"] == .integer(1))
        #expect(jpeg.pictures.isEmpty)
        let text = try await fixture.run(small.merging(["measurements_only": .bool(true)]) { _, new in new },
                                         limits: .init(textBytes: 1))
        #expect(text.code == .tooLarge)
        #expect(text.fields["field"] == .string("text_bytes") && text.fields["limit"] == .integer(1))
        #expect(text.pictures.isEmpty)
    }

    @Test func reportsTheCropInRealPixelsAndKeepsTheTriedSettingsOutOfTheEdit() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let stockFolder = fixture.files.stocks.appendingPathComponent("toy")
        let trialFolder = fixture.files.stocks.appendingPathComponent("trial")
        try FileManager.default.copyItem(at: stockFolder, to: trialFolder)
        let manifest = trialFolder.appendingPathComponent(Stock.manifestName)
        let data = try Data(contentsOf: manifest)
        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json["id"] = "trial"
        try JSONSerialization.data(withJSONObject: json).write(to: manifest)
        let model = agentFixtureModel(fixture.files)
        await model.open(fixture.files.roll)
        await model.manualRestoreTask?.value
        model.showFrame()
        let frame = try #require(model.shownFrame)
        model.manualReadySources[frame.url] = try SourceDigests.read(frame.url)
        let state = AgentState()
        let reference = try #require(state.references.reference(for: frame, in: model))
        let trial = try #require(model.installedStocks.firstIndex { $0.id == "trial" })
        let revision = try #require(AgentReferences.stockRevision(model.installedStocks[trial], renderDigest: model.stockDigests[trial]))
        let undo = UndoManager()
        model.manualUndoManager = undo
        let untouched = model.manualEdits[frame.url]
        let recipes = model.manualRecipes
        let stock = model.stockIndex(for: frame)
        let arguments: AgentObject = [
            "reference": reference.value,
            "crop": AgentFrameLook.rectangle(CGRect(x: 0.25, y: 0.25, width: 0.25, height: 0.5)),
            "try_settings": .object(["exposure": .number(1.5), "stock": .object(["id": .string("trial"), "revision": .string(revision)])]),
        ]
        let context = AgentToolContext(model: model, state: state, connectionID: UUID(), openingID: reference.openingID,
                                       stage: .two, deadline: ContinuousClock.now.advanced(by: .seconds(20)),
                                       checkAccess: { _ in }, reportProgress: { _, _ in })
        let handler = AgentFrameView.handler { _, request in
            #expect(request.pixels == 2048)
            guard case .film(let index, let settings, _) = request.picture else { throw AgentCode.internalError }
            #expect(index == trial)
            #expect(settings.manual.adjustments.exposureEV == 1.5)
            return try fixture.render(request)
        }
        let result = try await handler.run(.init(tool: "view_frame", arguments: arguments), context)
        #expect(result.code == nil)
        #expect(result.fields["pixel_size"] == AgentFrameLook.size(512, 512))
        let crop = try agentTestObject(result.fields["crop"])
        #expect(crop["full_pixel_size"] == AgentFrameLook.size(2048, 1024))
        #expect(crop["rectangle"] == arguments["crop"])
        #expect(model.manualEdits[frame.url] == untouched)
        #expect(model.stockIndex(for: frame) == stock)
        #expect(model.selectedFrame?.url == frame.url)
        #expect(model.manualRecipes == recipes)
        #expect(!undo.canUndo && !undo.canRedo)
    }

    @Test func aTriedEditIsThePictureTheSameEditGives() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model
        let settled = fixture.frames[0], untouched = fixture.frames[1], pinned = fixture.frames[2]
        _ = try await fixture.adjust([fixture.reference(settled)], [
            "light": .object(["contrast": .integer(12), "exposure": .number(0.3)]),
            "geometry": .object(["straighten": .number(-1.31)]),
        ])
        let trial: AgentObject = [
            "light": .object(["exposure": .number(0.7)]), "presence": .object(["clarity": .integer(-8)]),
            "balance": .object(["warmth": .integer(9)]),
            "geometry": .object(["crop_to": .object(["aspect": .string("3:4"), "center": .object(["x": .number(0.35), "y": .number(0.5)])])]),
        ]
        // Auto has moved since this frame's edit, so clearing the edit prints it anew.
        _ = try await fixture.adjust([fixture.reference(pinned)], ["light": .object(["exposure": .integer(1)])])
        model.manualEdits[pinned.url]?.baseline.baseRender.printExposure += 0.5
        let clearing: AgentObject = ["light": .object(["exposure": .integer(0)])]
        for (frame, trial) in [(settled, trial), (untouched, trial), (pinned, clearing)] {
            var seen: [DevelopSettings] = []
            func view(_ arguments: AgentObject) async throws -> AgentToolResult {
                let reference = try fixture.reference(frame)
                let context = AgentToolContext(model: model, state: fixture.state, connectionID: fixture.connection,
                                               openingID: reference.openingID, stage: .two,
                                               deadline: ContinuousClock.now.advanced(by: .seconds(20)),
                                               checkAccess: { _ in }, reportProgress: { _, _ in })
                let handler = AgentFrameView.handler { _, request in
                    guard case .film(_, let settings, _) = request.picture else { throw AgentCode.internalError }
                    seen.append(settings)
                    return .init(image: try Self.picture(width: 32, height: 32), source: try #require(SourceStamp.of(frame.url)))
                }
                let result = try await handler.run(.init(tool: "view_frame", arguments: ["reference": reference.value]
                    .merging(arguments) { $1 }), context)
                let descriptor = try #require(AgentCatalogue.tools(at: .two).first { $0.name == "view_frame" })
                return AgentResultBuilder.build(result, for: descriptor, stage: .two)
            }
            let before = model.manualAdjustments(for: frame), edits = model.manualEdits[frame.url]
            let tried = try await view(["try_settings": .object(trial)])
            try #require(tried.code == nil)
            #expect(model.manualAdjustments(for: frame) == before && model.manualEdits[frame.url] == edits)

            let written = try await fixture.adjust([fixture.reference(frame)], trial)
            #expect(try fixture.outcomes(written)[0]["outcome"] == .string("applied"))
            let after = try await view([:])
            #expect(after.fields["geometry"] == nil)
            #expect(tried.fields["geometry"] == trial["geometry"].map { _ in
                AgentGeometryCodec.encode(model.manualAdjustments(for: frame).geometry)
            })
            try #require(seen.count == 2)
            #expect(seen[0] == seen[1])
        }
        #expect(model.manualEdits[pinned.url] == nil)
    }

    @Test func triedSettingsAreRefusedByTheirOwnField() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        func refuse(_ trial: AgentObject) async throws -> AgentToolResult {
            try await fixture.run(["reference": fixture.reference.value, "try_settings": .object(trial)], stage: .two) { _, _ in
                Issue.record("Refused settings reached the renderer")
                throw AgentCode.internalError
            }
        }
        let twice = try await refuse(["exposure": .integer(1), "light": .object(["exposure": .integer(1)])])
        #expect(twice.code == .invalidArguments && twice.fields["field"] == .string("try_settings.exposure"))
        let far = try await refuse(["light": .object(["contrast": .integer(120)])])
        #expect(far.code == .outOfRange && far.fields["field"] == .string("try_settings.light.contrast"))
        #expect(far.fields["maximum"] == .integer(100))
        let outside = try await refuse(["geometry": .object([
            "straighten": .integer(20), "crop": .object(["x": .integer(0), "y": .integer(0), "width": .integer(1), "height": .integer(1)]),
        ])])
        #expect(outside.code == .outOfRange && outside.fields["field"] == .string("try_settings.geometry.crop"))
        #expect(outside.fields["next"] == .string(AgentResultBuilder.RefusalAdvice.cropLeavesPicture.rawValue))
    }

    @Test func onlyLaterStagesSeeAnUnopenedFrameOrItsCover() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let other = try #require(fixture.model.roll?.frames.first(where: { $0 != fixture.frame }))
        let verified = try SourceDigests.read(other.url)
        fixture.model.manualReadySources[other.url] = verified
        let reference = try #require(fixture.state.references.reference(for: other, in: fixture.model))
        let arguments = ["reference": reference.value, "measurements_only": .bool(true)]
        let denied = try await fixture.run(arguments)
        #expect(denied.code == .frameNotOpen)
        let allowed = try await fixture.run(arguments, stage: .two) { _, request in
            #expect(request.frame == other)
            let image = try Self.picture(width: 16, height: 16)
            return .init(image: image, source: verified.source)
        }
        #expect(allowed.code == nil)
        let viewed = try AgentFrameReference(#require(allowed.fields["reference"]))
        #expect(viewed.frameID == reference.frameID)
        #expect(viewed.revision != nil)
        #expect(allowed.fields["frame_changed"] == .bool(false))
        #expect(fixture.model.shownFrame == fixture.frame)
        let hidden = try await fixture.run(["overlay_mask_id": .string(UUID().uuidString)], stage: .two)
        #expect(hidden.code == .invalidArguments)
    }

    @Test func waitsForTheRawToSettleBeforeReturningTheSharedRevision() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try Data("Replacement fixture bytes".utf8).write(to: fixture.frame.url, options: .atomic)
        let source = try #require(SourceStamp.of(fixture.frame.url))
        #expect(source != fixture.stamp)

        let pending = try await fixture.run { _, _ in
            throw AgentCode.internalError
        }
        #expect(pending.code == .notReady)
        #expect(pending.fields["reason"] == .string("raw_settling"))
        #expect(pending.pictures.isEmpty)

        try await Task.sleep(for: .milliseconds(2100))
        let ready = try await fixture.run { _, _ in
            let image = try Self.picture(width: 16, height: 16)
            return .init(image: image, source: source)
        }
        #expect(ready.code == nil)
        #expect(ready.pictures.count == 1)
        let reference = try AgentFrameReference(#require(ready.fields["reference"]))
        #expect(reference.revision != nil)
        #expect(reference == fixture.state.references.reference(for: fixture.frame, in: fixture.model))
        #expect(try fixture.state.references.resolve(reference, in: fixture.model, forWrite: true) == fixture.frame)
    }

    @Test func drawsTheMaskAfterMeasuringTheUnmarkedPicture() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let mask = Mask(components: [MaskComponent(shape: .linear(.init(full: .init(x: 0, y: 0), zero: .init(x: 1, y: 1))))])
        let stock = try #require(fixture.model.stock(for: fixture.frame))
        let baseline = AutomaticBaseline.original(sourceSHA256: "fixture", stockID: stock.id, stockDigest: stock.digest,
                                                  controls: fixture.model.controls(for: fixture.frame),
                                                  baseRender: Recipe.Render(settings: DevelopSettings(), grain: .off))
        let masks = try MaskSet(masks: [mask])
        fixture.model.manualEdits[fixture.frame.url] = ManualEdit(adjustments: .identity.settingMasks(masks), baseline: baseline)
        let plain = try await fixture.run(["long_side_px": .integer(64)], stage: .three)
        let overlay = try await fixture.run(["long_side_px": .integer(64), "overlay_mask_id": .string(mask.id.uuidString)],
                                            stage: .three) { _, request in
            #expect(request.cover?.maskID == mask.id)
            let picture = try fixture.render(request)
            let cover = RegionCoverage(values: [255, 255, 0, 0], width: 2, height: 2, fractions: AgentFrameLook.Crop.full)
            return .init(image: picture.image, source: picture.source, limits: picture.limits, cover: cover)
        }
        try #require(plain.code == nil && overlay.code == nil)
        #expect(overlay.fields["measurements"] == plain.fields["measurements"])
        #expect(overlay.pictures != plain.pictures)
        let jpeg = try #require(overlay.pictures.first)
        let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let top = try #require(FrameMeasurements.measure(image, region: CGRect(x: 0, y: 0, width: 1, height: 0.25)))
        let bottom = try #require(FrameMeasurements.measure(image, region: CGRect(x: 0, y: 0.75, width: 1, height: 0.25)))
        #expect(top.channelMeans.red > bottom.channelMeans.red + 50)
    }

    @Test(arguments: [nil, CGRect(x: 0.25, y: 0, width: 0.5, height: 1)] as [CGRect?])
    func theMaskLiesOnTheSamePartOfACroppedPicture(closer: CGRect?) async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let mask = Mask(components: [MaskComponent(shape: .linear(.init(full: .init(x: 0, y: 0), zero: .init(x: 1, y: 1))))])
        let stock = try #require(fixture.model.stock(for: fixture.frame))
        let baseline = AutomaticBaseline.original(sourceSHA256: "fixture", stockID: stock.id, stockDigest: stock.digest,
                                                  controls: fixture.model.controls(for: fixture.frame),
                                                  baseRender: Recipe.Render(settings: DevelopSettings(), grain: .off))
        // The picture is the frame's right half, and the mask covers all but the frame's last quarter: the picture's left half.
        let adjustments = ManualAdjustments.identity.settingMasks(try MaskSet(masks: [mask]))
            .settingGeometry(try GeometrySettings(crop: .init(x: 0.5, y: 0, width: 0.5, height: 1), aspectLock: .free))
        fixture.model.manualEdits[fixture.frame.url] = ManualEdit(adjustments: adjustments, baseline: baseline)
        let reference = try #require(fixture.state.references.reference(for: fixture.frame, in: fixture.model))
        var arguments: AgentObject = ["reference": reference.value, "long_side_px": .integer(256),
                                      "overlay_mask_id": .string(mask.id.uuidString)]
        arguments["crop"] = closer.map(AgentFrameLook.rectangle)
        let result = try await fixture.run(arguments, stage: .three) { _, request in
            let picture = try fixture.render(request)
            let asked = try #require(request.cover?.fractions), width = 400
            let row = (0..<width).map { column -> UInt8 in
                asked.minX + (Double(column) + 0.5) / Double(width) * asked.width < 0.75 ? 255 : 0
            }
            return .init(image: picture.image, source: picture.source, limits: picture.limits,
                         cover: RegionCoverage(values: row + row, width: width, height: 2, fractions: asked))
        }
        try #require(result.code == nil)
        let jpeg = try #require(result.pictures.first)
        let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        func red(_ x: Double) throws -> Double {
            try #require(FrameMeasurements.measure(image, region: CGRect(x: x, y: 0.25, width: 0.08, height: 0.5))).channelMeans.red
        }
        #expect(try red(0.40) > red(0.52) + 50)
        #expect(try abs(red(0.05) - red(0.40)) < 5 && abs(red(0.52) - red(0.9)) < 5)
    }

    /// The cover is of the frame, so where it shows on the picture follows the frame's own turn, tilt and crop.
    @Test(arguments: [
        GeometrySettings.identity.settingOrientation(.init(quarterTurns: 1)),
        try! GeometrySettings.identity.settingStraighten(8),
        try! GeometrySettings(crop: .init(x: 0.3, y: 0.2, width: 0.6, height: 0.7), aspectLock: .free).settingStraighten(-6),
    ], [nil, CGRect(x: 0.2, y: 0.3, width: 0.6, height: 0.5)] as [CGRect?])
    func theMaskFollowsATurnedOrStraightenedPicture(geometry: GeometrySettings, closer: CGRect?) async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let mask = Mask(components: [MaskComponent(shape: .linear(.init(full: .init(x: 0, y: 0), zero: .init(x: 1, y: 1))))])
        let stock = try #require(fixture.model.stock(for: fixture.frame))
        let baseline = AutomaticBaseline.original(sourceSHA256: "fixture", stockID: stock.id, stockDigest: stock.digest,
                                                  controls: fixture.model.controls(for: fixture.frame),
                                                  baseRender: Recipe.Render(settings: DevelopSettings(), grain: .off))
        fixture.model.manualEdits[fixture.frame.url] = ManualEdit(
            adjustments: ManualAdjustments.identity.settingMasks(try MaskSet(masks: [mask])).settingGeometry(geometry), baseline: baseline)
        let source = AgentGeometryCodec.validationSourceDimensions(for: fixture.frame)
        let resolved = try ResolvedGeometry(geometry, sourceWidth: source.width, sourceHeight: source.height)
        let side = 256, longest = max(resolved.outputWidth, resolved.outputHeight)
        let whole = try Self.picture(width: side * resolved.outputWidth / longest, height: side * resolved.outputHeight / longest)
        let reference = try #require(fixture.state.references.reference(for: fixture.frame, in: fixture.model))
        var arguments: AgentObject = ["reference": reference.value, "long_side_px": .integer(256),
                                      "overlay_mask_id": .string(mask.id.uuidString)]
        arguments["crop"] = closer.map(AgentFrameLook.rectangle)
        let result = try await fixture.run(arguments, stage: .three) { _, _ in
            // Covers the left 55% of the frame.
            let width = 400, row = (0..<width).map { UInt8($0 < 220 ? 255 : 0) }
            return .init(image: whole, source: try #require(SourceStamp.of(fixture.frame.url)),
                         cover: RegionCoverage(values: row + row, width: width, height: 2, fractions: CGRect(x: 0, y: 0, width: 1, height: 1)))
        }
        try #require(result.code == nil)
        let jpeg = try #require(result.pictures.first)
        let decoded = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(decoded, 0, nil))
        let region = closer ?? CGRect(x: 0, y: 0, width: 1, height: 1), size = 0.06
        var covered: [Double] = [], bare: [Double] = []
        for x in stride(from: 0.1, through: 0.9, by: 0.1) {
            for y in stride(from: 0.1, through: 0.9, by: 0.1) {
                let across = resolved.outputToSource(CGPoint(x: region.minX + x * region.width, y: region.minY + y * region.height)).x
                guard abs(across - 0.55) > 0.08 else { continue }
                let patch = CGRect(x: x - size / 2, y: y - size / 2, width: size, height: size)
                let red = try #require(FrameMeasurements.measure(image, region: patch)).channelMeans.red
                if across < 0.55 { covered.append(red) } else { bare.append(red) }
            }
        }
        try #require(covered.count > 5 && bare.count > 5)
        #expect(try #require(covered.min()) > #require(bare.max()) + 40)
    }

    @Test func viewsAskedForTogetherAreDrawnInTurnAndOfTheEditThereByThen() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        var isHeld = true, drawn: [Int] = [], drawing = 0, mostAtOnce = 0
        let calls = (16...23).map { side in
            Task {
                try await fixture.run(["long_side_px": .integer(Int64(side))]) { _, request in
                    drawn.append(request.pixels)
                    drawing += 1
                    mostAtOnce = max(mostAtOnce, drawing)
                    defer { drawing -= 1 }
                    while isHeld { try await Task.sleep(for: .milliseconds(5)) }
                    return try fixture.render(request)
                }
            }
        }
        defer { for call in calls { call.cancel() } }
        try await Task.sleep(for: .milliseconds(100))
        #expect(drawn == [16, 17])
        calls[5].cancel()
        let model = fixture.model
        let baseline = try AutomaticBaseline(sourceSHA256: SourceDigests.read(fixture.frame.url).sha256, stockID: #require(model.stock(for: fixture.frame)).id,
                                             stockDigest: #require(model.stockDigests.first), controls: model.controls(for: fixture.frame), aim: PrintAim(),
                                             analysisVersion: "fixture", baseRender: Recipe.Render(settings: DevelopSettings(), grain: .off), origin: .original)
        model.manualEdits[fixture.frame.url] = ManualEdit(adjustments: try ManualAdjustments(exposureEV: 1), baseline: baseline)
        let edited = try #require(fixture.state.references.reference(for: fixture.frame, in: model))
        isHeld = false
        for (index, call) in calls.enumerated() where index != 5 {
            let result = try await call.value
            #expect(result.code == nil && result.pictures.count == 1)
            #expect(result.fields["reference"] == (index < 2 ? fixture.reference : edited).value)
            #expect(result.fields["frame_changed"] == .bool(index < 2))
        }
        await #expect(throws: CancellationError.self) { try await calls[5].value }
        #expect(drawn == [16, 17, 18, 19, 20, 22, 23] && mostAtOnce == 2)
    }

    @Test func aTurnThatComesTooLateIsRefused() async throws {
        let line = AgentLine(places: 1)
        let first = Task {
            try await line.wait(until: .now + .seconds(5), orRefuse: .appBusy) {
                try await Task.sleep(for: .seconds(5))
                return AgentToolResult()
            }
        }
        try await Task.sleep(for: .milliseconds(20))
        await #expect(throws: AgentCode.appBusy) {
            try await line.wait(until: .now + .milliseconds(50), orRefuse: .appBusy) {
                Issue.record("A call ran out of its turn")
                return AgentToolResult()
            }
        }
        first.cancel()
        _ = await first.result
        #expect(line.isFree)
    }

    /// A place can come free while the main actor is too busy for the timer of the call behind it.
    @Test func aPlaceThatComesFreePastTheDeadlineGoesToTheNextInLine() async throws {
        let line = AgentLine(places: 1), deadline = ContinuousClock.now + .milliseconds(60)
        var isHeld = true
        let first = Task {
            try await line.wait(until: .now + .seconds(5), orRefuse: .appBusy) {
                while isHeld { try await Task.sleep(for: .milliseconds(5)) }
                while ContinuousClock.now < deadline {}
                return AgentToolResult()
            }
        }
        let late = Task {
            try await line.wait(until: deadline, orRefuse: .appBusy) {
                Issue.record("A call ran out of its turn")
                return AgentToolResult()
            }
        }
        let next = Task { try await line.wait(until: .now + .seconds(5), orRefuse: .appBusy) { AgentToolResult() } }
        try await Task.sleep(for: .milliseconds(20))
        isHeld = false
        await #expect(throws: AgentCode.appBusy) { try await late.value }
        #expect(try await first.value.code == nil)
        #expect(try await next.value.code == nil)
    }

    @Test func reportsAnEditMadeDuringTheRenderAndKeepsTheOriginalReference() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let result = try await fixture.run { _, request in
            let image = try fixture.render(request)
            let verified = try SourceDigests.read(fixture.frame.url)
            fixture.model.manualEdits[fixture.frame.url] = try agentTestEdit(verified.sha256, exposure: 2)
            return image
        }
        #expect(result.code == nil)
        #expect(result.fields["frame_changed"] == .bool(true))
        #expect(result.fields["reference"] == fixture.reference.value)
    }

    #if DEBUG
    @Test(.enabled(if: FileManager.default.fileExists(atPath: cc0.path), "Stage the verified CC0 samples"))
    func aDevelopServesACachedPictureAndRefusesAnotherSize() async throws {
        try #require(try SourceDigests.read(Self.cc0).sha256 == "cbbd0930c7d8706dff84c68a2004454266e6fd0d8354f5f76a106b5d776e0223")
        let fixture = try await Fixture(raw: Self.cc0)
        defer { fixture.remove() }
        let films = try #require(fixture.model.films)
        let cached = try #require(await films.frameNeutral(fixture.frame, lens: .default, space: .sRGB, pixels: 144))
        films.isDevelopRunning = true
        defer { films.isDevelopRunning = false }
        let hit = try await fixture.run(["picture": .string("neutral"), "long_side_px": .integer(144)], render: AgentFrameLook.render)
        #expect(hit.code == nil && hit.pictures.count == 1)
        #expect(max(cached.width, cached.height) == 144)
        let miss = try await fixture.run(["picture": .string("neutral"), "long_side_px": .integer(145)], render: AgentFrameLook.render)
        #expect(miss.code == .developing && miss.pictures.isEmpty)
        #expect(miss.fields["busy"] == .string("developing"))
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: cc0.path), "Stage the verified CC0 samples"),
          arguments: ["raw", "previews", "disconnect", "opening", "quitting"])
    func aHeldPictureCannotCrossTheSocketAfterItsAuthorityChanges(_ change: String) async throws {
        try #require(try SourceDigests.read(Self.cc0).sha256 == "cbbd0930c7d8706dff84c68a2004454266e6fd0d8354f5f76a106b5d776e0223")
        let fixture = try await Fixture(raw: Self.cc0)
        defer { fixture.remove() }
        let container = try agentTestContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let service = AgentService(container: container)
        service.start(for: fixture.model)
        try service.setEnabled(true)
        let peer = try ChannelSocket.connect(to: ChannelSocket.path(in: container))
        defer { peer.close() }
        try await ChannelBootstrap.client(on: peer, hostName: "fixture P12")
        let status = AgentCall(tool: "status")
        try await peer.send(.call(status))
        _ = try await peer.receive()
        let client = try #require(service.state.connections.values.first)
        let opening = try #require(service.state.openingID)
        try #require(service.allow(client.id, opening: opening, changeEdits: false, seePreviews: true))
        let call = AgentCall(tool: "view_frame", arguments: ["long_side_px": .integer(144), "picture": .string("neutral")])
        try await peer.send(.call(call))
        let before = try #require(await peer.receive())
        try #require(before.pictures.count == 1, "The fixture must produce a picture before the hold. \(before.message)")
        try #require(service.armDebugHold("view_frame"))
        let held = AgentCall(tool: call.tool, arguments: call.arguments)
        try await peer.send(.call(held))
        #expect(try await peer.receive()?.message == .progress(id: held.id, completed: 0, total: nil))
        switch change {
        case "raw":
            try Data("Replaced while held".utf8).write(to: fixture.frame.url, options: .atomic)
            service.releaseDebugHold()
            let reply = try #require(await peer.receive())
            let error = AgentResultBuilder.error(.sourceUnavailable)
            #expect(reply.message == .reply(id: held.id, fields: error.fields, code: .sourceUnavailable, pictureLengths: []))
            #expect(reply.pictures.isEmpty)
        case "previews":
            service.state.connections[client.id]?.grant = .allowed(.init(openingID: opening, changeEdits: false, seePreviews: false))
            service.releaseDebugHold()
            let reply = try #require(await peer.receive())
            let error = AgentResultBuilder.error(.previewsNotAllowed)
            #expect(reply.message == .reply(id: held.id, fields: error.fields, code: .previewsNotAllowed, pictureLengths: []))
            #expect(reply.pictures.isEmpty)
        case "quitting":
            service.debugPictureReleaseCheck = { fixture.model.isQuitting ? .appBusy : nil }
            fixture.model.isQuitting = true
            service.releaseDebugHold()
            let reply = try #require(await peer.receive())
            let next = "Argent is quitting. Wait for it to finish, then try again."
            #expect(reply.message == .reply(id: held.id, fields: ["busy": .string("quitting"), "next": .string(next)],
                                              code: .appBusy, pictureLengths: []))
            #expect(reply.pictures.isEmpty)
            fixture.model.isQuitting = false
        case "disconnect":
            service.disconnect(client.id)
            #expect(try await peer.receive()?.message == .accessEnded(code: .notAllowed))
            #expect(try await peer.receive() == nil)
        default:
            await fixture.model.open(fixture.files.roll)
            #expect(try await peer.receive()?.message == .accessEnded(code: .rollChanged))
            #expect(try await peer.receive() == nil)
        }
        await service.stop()
    }
    #endif

    private nonisolated static var cc0: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("samples/ILCE-7M4_DSC06676_FullFrame-LossLess-Compressed-Small.ARW")
    }

    @Test(arguments: ["2026-07-28", "2025-11-25", "2025-06-18"])
    func picturesOmitTheStructuredCopyAndMeasurementsKeepIt(_ version: String) async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let arguments: AgentObject = ["long_side_px": .integer(32)]
        let photos = try await fixture.run(arguments)
        let numbers = try await fixture.run(arguments.merging(["measurements_only": .bool(true)]) { _, new in new })
        try #require(photos.pictures.count == 1 && photos.code == nil && numbers.code == nil)
        let backend = ViewBackend(picture: photos, measurements: numbers)
        let input = Pipe(), output = Pipe()
        let writer = input.fileHandleForWriting
        let reader = output.fileHandleForReading
        let runner = Task.detached {
            defer { try? output.fileHandleForWriting.close() }
            try await MCPServer(backend: backend, version: "fixture", stage: .one)
                .run(input: input.fileHandleForReading, output: output.fileHandleForWriting)
        }
        defer {
            try? writer.close()
            try? reader.close()
            runner.cancel()
        }
        func send(_ method: String, id: Int64? = nil, _ params: AgentObject = [:]) throws {
            var message: AgentObject = ["jsonrpc": .string("2.0"), "method": .string(method), "params": .object(params)]
            message["id"] = id.map(AgentValue.integer)
            let bytes = try JSONEncoder().encode(message)
            try writer.write(contentsOf: bytes + Data([0x0a]))
        }
        var lines = reader.bytes.lines.makeAsyncIterator()
        func receive() async throws -> AgentObject {
            let line = try #require(try await lines.next())
            return try JSONDecoder().decode(AgentObject.self, from: Data(line.utf8))
        }
        let modern = version == "2026-07-28"
        if !modern {
            try send("initialize", id: 1, ["protocolVersion": .string(version), "capabilities": .object([:]),
                                           "clientInfo": .object(["name": .string("Fixture"), "version": .string("1")])])
            let reply = try await receive()
            #expect(try agentTestObject(reply["result"])["protocolVersion"] == .string(version))
            try send("notifications/initialized")
        }
        for measurementsOnly in [false, true] {
            var params: AgentObject = ["name": .string("view_frame"),
                                      "arguments": .object(["measurements_only": .bool(measurementsOnly), "long_side_px": .integer(32)])]
            if modern {
                params["_meta"] = .object(["io.modelcontextprotocol/protocolVersion": .string(version),
                                           "io.modelcontextprotocol/clientCapabilities": .object([:])])
            }
            try send("tools/call", id: measurementsOnly ? 3 : 2, params)
            let reply = try await receive()
            let result = try agentTestObject(reply["result"])
            guard case .array(let blocks)? = result["content"] else {
                Issue.record("Expected a tool content array.")
                continue
            }
            let text = try agentTestObject(blocks.last)
            #expect(text["type"] == .string("text"))
            let payload = try JSONDecoder().decode(AgentObject.self, from: Data(agentTestString(text["text"]).utf8))
            if measurementsOnly {
                #expect(blocks.count == 1)
                #expect(.object(payload) == result["structuredContent"])
                #expect(payload == numbers.fields)
            } else {
                #expect(blocks.count == 2)
                #expect(result["structuredContent"] == nil)
                let image = try agentTestObject(blocks.first)
                #expect(image["type"] == .string("image"))
                #expect(image["mimeType"] == .string("image/jpeg"))
                #expect(image["data"] == .string(photos.pictures[0].base64EncodedString()))
                #expect(payload == photos.fields)
            }
        }
        var invalid: AgentObject = ["name": .string("view_frame"), "arguments": .object(["long_side_px": .integer(1537)])]
        if modern {
            invalid["_meta"] = .object(["io.modelcontextprotocol/protocolVersion": .string(version),
                                         "io.modelcontextprotocol/clientCapabilities": .object([:])])
        }
        try send("tools/call", id: 4, invalid)
        let rejected = try agentTestObject((try await receive())["result"])
        let bounds = try agentTestObject(rejected["structuredContent"])
        #expect(rejected["isError"] == .bool(true))
        #expect(bounds["code"] == .string("out_of_range"))
        #expect(bounds["field"] == .string("arguments.long_side_px"))
        #expect(bounds["minimum"] == .integer(1) && bounds["maximum"] == .integer(1536))
        try writer.close()
        try await runner.value
    }

    private struct ViewBackend: AgentBackend {
        let picture: AgentToolResult
        let measurements: AgentToolResult

        func call(_ call: AgentCall, clientName: String?,
                  progress: @escaping @Sendable (Double, Double?) async -> Void) async -> AgentToolResult {
            call.arguments["measurements_only"] == .bool(true) ? measurements : picture
        }
    }

    private static func picture(width: Int, height: Int) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: width, height: max(height, 1), bitsPerComponent: 8,
                                            bytesPerRow: 0, space: OutputSpace.sRGB.colorSpace,
                                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: max(height, 1)))
        return try #require(context.makeImage())
    }
}

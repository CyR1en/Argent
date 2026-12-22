import ArgentAgent
@testable import ArgentApp
import ArgentCore
@testable import ArgentRoll
import Foundation
import Testing

@MainActor @Suite(.serialized)
struct AgentPerFrameEditTests {
    @Test func aCropAndLightOfItsOwnOnEachFrameEqualsTheEditsMadeSinglyAndByHand() async throws {
        let batch = try await BatchEditFixture.open(), single = try await BatchEditFixture.open(), hand = try await BatchEditFixture.open()
        defer { batch.remove(); single.remove(); hand.remove() }
        typealias Edit = (aspect: GeometrySettings.AspectRatio, x: Float, y: Float, exposure: Float)
        let edits: [Edit] = [(.threeByFour, 0.3, 0.5, 0.5), (.threeByFour, 0.8, 0.4, -0.25), (.custom(width: 1, height: 1), 0.5, 0.2, 1.1)]
        let frames = Array(batch.frames.prefix(edits.count))
        let patches: [AgentObject] = edits.map { edit in
            ["light": .object(["exposure": AgentResultBuilder.decimal(edit.exposure)]), "geometry": .object(["crop_to": .object([
                "aspect": .string(AgentGeometryCodec.formatAspectLock(edit.aspect)),
                "center": .object(["x": AgentResultBuilder.decimal(edit.x), "y": AgentResultBuilder.decimal(edit.y)]),
            ])])]
        }

        let result = try await batch.adjust(zip(frames, patches).map { (try batch.reference($0), $1) })
        #expect(try batch.outcomes(result).map { $0["save"] } == Array(repeating: .string("saved"), count: edits.count))
        #expect(batch.state.changes.count == 1 && batch.state.changes.first?.frames == frames.map(\.url))
        #expect(batch.manager.undoActionName == "Agent: Adjustments on 3 Frames")

        for (index, edit) in edits.enumerated() {
            let one = try await single.adjust([single.reference(single.frames[index])], patches[index])
            #expect(try single.outcomes(one).first?["save"] == .string("saved"))
            let frame = hand.frames[index], model = hand.model
            try await hand.openInspector(on: frame)
            let (width, height) = AgentGeometryCodec.validationSourceDimensions(for: frame)
            model.setGeometry(try model.geometrySettings(for: frame).settingAspectLock(edit.aspect)
                .settingLargestCrop(around: MaskPoint(x: edit.x, y: edit.y), sourceWidth: width, sourceHeight: height), for: frame)
            model.beginLightAdjusting(for: frame)
            model.moveLight(.light(.exposure), to: edit.exposure, for: frame)
            model.endLightAdjusting(for: frame)
        }
        #expect(single.state.changes.count == edits.count)
        try await hand.model.flushManualSaves()
        var crops: [GeometrySettings.CropRect] = []
        for (index, edit) in edits.enumerated() {
            let made = try #require(batch.model.manualEdits[frames[index].url])
            #expect(made == single.model.manualEdits[single.frames[index].url])
            #expect(made == hand.model.manualEdits[hand.frames[index].url])
            #expect(made.adjustments.exposureEV == edit.exposure && made.adjustments.geometry.aspectLock == edit.aspect)
            crops.append(made.adjustments.geometry.crop)
        }
        #expect(Set(crops.map(\.x)).count == 3)

        batch.manager.undo()
        #expect(!batch.manager.canUndo && frames.allSatisfy { batch.model.manualEdits[$0.url] == nil })
        try await batch.model.flushManualSaves()
        let reopened = try await BatchEditFixture.openModel(batch.fixture)
        #expect(frames.allSatisfy { !reopened.hasManualAdjustments($0) })
    }

    @Test func oneUndoPutsBackEditsLooksAndDevelopReceipts() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, frames = Array(fixture.frames.prefix(3))
        _ = try await fixture.adjust([
            (fixture.reference(frames[0]), ["light": .object(["contrast": .integer(7)]), "look": .object(["rated_at": .integer(1)])]),
            (fixture.reference(frames[1]), ["presence": .object(["clarity": .integer(9)])]),
        ])
        for frame in frames.prefix(2) { try await fixture.recordDevelop(of: frame) }
        fixture.manager.removeAllActions()
        struct State: Equatable {
            let edit: ManualEdit?, own: FrameControls, saved: ManualEdit?, savedOwn: FrameControls?, develops: [Recipe.Develop]?
        }
        func states() throws -> [State] {
            try frames.map { frame in
                let file = RecipeStore.besideRaw(frame.url)
                let recipe = FileManager.default.fileExists(atPath: file.path) ? try Recipe.decodeStrict(Data(contentsOf: file)) : nil
                return State(edit: model.manualEdits[frame.url], own: model.frameControls(frame), saved: recipe?.manual,
                             savedOwn: recipe?.frame ?? FrameControls(), develops: recipe?.develops ?? [])
            }
        }
        let before = try states()
        try #require(before.map(\.develops?.count) == [1, 1, 0])

        let result = try await fixture.adjust([
            (fixture.reference(frames[0]), ["light_offset": .object(["contrast": .integer(5)]), "look": .object(["rated_at": .null])]),
            (fixture.reference(frames[1]), ["geometry": .object(["quarter_turns": .integer(1)])]),
            (fixture.reference(frames[2]), ["look": .object(["halation": .integer(model.output.halation == 40 ? 41 : 40)])]),
        ], beside: ["balance": .object(["warmth": .integer(4)])])
        #expect(try fixture.outcomes(result).allSatisfy { $0["save"] == .string("saved") })
        let after = try states()
        #expect(zip(before, after).allSatisfy { $0.edit != $1.edit && $0.saved != $1.saved })
        #expect(after.map(\.develops) == before.map(\.develops))
        #expect(model.manualAdjustments(for: frames[0]).contrast == 12 && model.frameControls(frames[0]).isEmpty)

        fixture.manager.undo()
        #expect(!fixture.manager.canUndo)
        try await model.flushManualSaves()
        #expect(try states() == before)
        fixture.manager.redo()
        try await model.flushManualSaves()
        #expect(try states() == after)
    }

    @Test func groupsBesideEditsReachEveryFrameWithItsOwn() async throws {
        let fixture = try await BatchEditFixture.open(), one = try await BatchEditFixture.open()
        defer { fixture.remove(); one.remove() }
        let frames = Array(fixture.frames.prefix(3))
        let shared: AgentObject = ["light": .object(["exposure": .number(0.5)]), "presence": .object(["clarity": .integer(6)])]
        let result = try await fixture.adjust([
            (fixture.reference(frames[0]), ["geometry": .object(["quarter_turns": .integer(1)])]),
            (fixture.reference(frames[1]), [:]),
            (fixture.reference(frames[2]), ["light_offset": .object(["contrast": .integer(-8)])]),
        ], beside: shared)
        #expect(try fixture.outcomes(result).allSatisfy { $0["outcome"] == .string("applied") })
        #expect(fixture.state.changes.count == 1)
        _ = try await one.adjust([one.reference(one.frames[1])], shared)
        #expect(fixture.model.manualEdits[frames[1].url] == one.model.manualEdits[one.frames[1].url])
        let values = frames.map(fixture.model.manualAdjustments)
        #expect(values.map(\.exposureEV) == [0.5, 0.5, 0.5] && values.map(\.presence.clarity) == [6, 6, 6])
        #expect(values.map(\.contrast) == [0, 0, -8] && values.map(\.geometry.orientation.quarterTurns) == [1, 0, 0])
        try await fixture.model.flushManualSaves()
    }

    @Test func theUndoTitleCoversTheGroupsOfEveryEntry() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        func group(_ name: String, _ control: String, _ value: Int64) -> AgentObject { [name: .object([control: .integer(value)])] }
        let turn = group("geometry", "quarter_turns", 1)
        let cases: [(AgentObject, AgentObject, AgentObject, String)] = [
            (group("light", "exposure", 1), group("light", "exposure", 2), [:], "Exposure"),
            (group("light", "exposure", 3), group("light_offset", "exposure", 1), [:], "Exposure"),
            (group("light", "exposure", 0), group("light", "contrast", 5), [:], "Light"),
            (group("balance", "warmth", 3), group("balance", "magenta", 3), [:], "Balance"),
            (turn, turn, [:], "Geometry"),
            (group("geometry", "quarter_turns", 2), group("light", "exposure", 1), [:], "Adjustments"),
            ([:], group("geometry", "quarter_turns", 3), group("presence", "clarity", 7), "Adjustments"),
        ]
        for (first, second, shared, title) in cases {
            let result = try await fixture.adjust([(fixture.reference(fixture.frames[0]), first), (fixture.reference(fixture.frames[1]), second)],
                                                  beside: shared)
            #expect(try fixture.outcomes(result).allSatisfy { $0["outcome"] == .string("applied") }, "\(title)")
            #expect(fixture.manager.undoActionName == "Agent: \(title) on 2 Frames")
        }
        try await fixture.model.flushManualSaves()
    }

    @Test func aCallWithAnUnusableEntryIsRefusedWholeAndNamesThePlace() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model
        let references = try fixture.frames.prefix(2).map(fixture.reference)
        let light: AgentObject = ["light": .object(["exposure": .integer(1)])], up: AgentValue = .object(["exposure": .integer(1)])
        func cropTo(_ aspect: String) -> AgentObject {
            ["geometry": .object(["crop_to": .object(["aspect": .string(aspect), "center": .object(["x": .number(0.5), "y": .number(0.5)])])])]
        }
        func points(_ inputs: Int64...) -> AgentValue {
            .array(inputs.map { .object(["input": .integer($0), "output": .integer($0)]) })
        }
        let absent: AgentValue = .object(["id": .string("absent"), "revision": .string(String(repeating: "a", count: 64))])
        typealias Advice = AgentResultBuilder.RefusalAdvice
        typealias Case = (second: AgentObject, shared: AgentObject, code: AgentCode, field: String?, next: Advice?)
        let cases: [Case] = [
            (light, light, .invalidArguments, "arguments.edits[0].light", .groupGivenTwice),
            (["light_offset": up], ["light": up], .invalidArguments, "arguments.edits[0].light", .groupGivenTwice),
            (["presence_offset": .object(["clarity": .integer(1)])], ["presence": .object(["clarity": .integer(1)])],
             .invalidArguments, "arguments.edits[1].presence_offset.clarity", .valueAndOffset),
            (["presence": .object(["clarity": .integer(1)])], ["presence_offset": .object(["clarity": .integer(1)])],
             .invalidArguments, "arguments.edits[1].presence.clarity", .valueAndOffset),
            (["balance": .object(["warmth": .integer(1)]), "balance_offset": .object(["warmth": .integer(1), "magenta": .integer(1)])], [:],
             .invalidArguments, "arguments.edits[1].balance_offset.warmth", .valueAndOffset),
            ([:], ["presence": .object(["clarity": .integer(1)]), "presence_offset": .object(["clarity": .integer(1)])],
             .invalidArguments, "arguments.presence_offset.clarity", .valueAndOffset),
            ([:], [:], .invalidArguments, "arguments.edits[1]", .entryWithoutEdit),
            (["light": .object(["contrast": .integer(101)])], [:], .outOfRange, "arguments.edits[1].light.contrast", nil),
            (cropTo("free"), [:], .invalidArguments, "arguments.edits[1].geometry.crop_to.aspect", nil),
            (["curves": .object(["tone": .object(["points": points(0, 90, 80, 255)])])], [:],
             .invalidArguments, "arguments.edits[1].curves.tone.points", nil),
            (["lens": .object(["defringe": .object(["purple_hue": .object(["low": .integer(20), "high": .integer(25)])])])], [:],
             .outOfRange, "arguments.edits[1].lens.defringe.purple_hue", nil),
            (["look": .object(["stock": absent])], [:], .stockMissing, "arguments.edits[1].look.stock", nil),
            ([:], ["look": .object(["stock": absent])], .stockMissing, "arguments.look.stock", nil),
            (light, ["references": .array(references.map(\.value))], .invalidArguments, nil, nil),
            (light, ["reference": references[0].value], .invalidArguments, nil, nil),
        ]
        for (index, row) in cases.enumerated() {
            let refused = try fixture.refusal(await fixture.adjust([(references[0], light), (references[1], row.second)], beside: row.shared))
            #expect(refused.code == row.code && refused.fields["field"] == row.field.map(AgentValue.string), "case \(index): \(refused)")
            if let next = row.next { #expect(refused.fields["next"] == .string(next.rawValue), "case \(index)") }
        }
        let contrast = try fixture.refusal(await fixture.adjust([(references[0], light), (references[1], ["light": .object(["contrast": .integer(101)])])]))
        #expect(contrast.fields["minimum"] == .integer(-100) && contrast.fields["maximum"] == .integer(100))

        let twice = try fixture.refusal(await fixture.adjust([(references[0], light), (references[0], light)]))
        #expect(twice.code == .invalidArguments && twice.fields["field"] == .string("arguments.edits[1].reference"))
        #expect(twice.fields["next"] == .string(Advice.frameGivenTwice.rawValue))
        let many = try fixture.refusal(await fixture.adjust(Array(repeating: (references[0], light), count: AgentCatalogue.adjustmentBatchLimit + 1)))
        #expect(many.code == .tooLarge && many.fields["field"] == .string("arguments.edits"))
        #expect(many.fields["limit"] == .integer(Int64(AgentCatalogue.adjustmentBatchLimit)))

        #expect(fixture.state.changes.isEmpty && !fixture.manager.canUndo)
        #expect(fixture.frames.allSatisfy { model.manualEdits[$0.url] == nil && model.frameControls($0).isEmpty })
        #expect(try fixture.frames.prefix(2).map(fixture.reference) == references)
    }

    @Test func aFrameThatCannotTakeItsEditIsLeftOutAlone() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, frames = Array(fixture.frames.prefix(6))
        let stale = try fixture.reference(frames[0])
        _ = try await fixture.adjust([
            (fixture.reference(frames[0]), ["light": .object(["contrast": .integer(3)])]),
            (fixture.reference(frames[2]), ["light": .object(["exposure": .integer(5)])]),
            (fixture.reference(frames[3]), ["presence": .object(["clarity": .integer(95)])]),
        ])
        try await fixture.openInspector(on: frames[1])
        let references = try [stale] + frames.dropFirst().map(fixture.reference)
        model.beginLightAdjusting(for: frames[1])
        let before = frames.map { model.manualEdits[$0.url] }
        let up: AgentObject = ["light_offset": .object(["exposure": .number(0.5)])]
        let thin: AgentObject = ["geometry": .object(["crop_to": .object([
            "aspect": .string("90:1"), "center": .object(["x": .number(0.5), "y": .number(0.5)]),
        ])])]
        let result = try await fixture.adjust(zip(references, [up, up, up, up, up, thin]).map { ($0, $1) },
                                              beside: ["presence_offset": .object(["clarity": .integer(10)])])
        let outcomes = try fixture.outcomes(result)
        #expect(outcomes.map { $0["code"] } == [
            .string("edit_changed"), .string("frame_busy"), .string("out_of_range"), .string("out_of_range"), nil, .string("invalid_arguments"),
        ])
        #expect(outcomes.map { $0["field"] } == [
            nil, nil, .string("arguments.edits[2].light_offset.exposure"), .string("arguments.presence_offset.clarity"), nil,
            .string("arguments.edits[5].geometry.crop_to"),
        ])
        #expect(outcomes[2]["minimum"] == .number(-10) && outcomes[2]["maximum"] == .number(0))
        #expect(outcomes[3]["minimum"] == .number(-195) && outcomes[3]["maximum"] == .number(5))
        #expect(outcomes[4]["outcome"] == .string("applied") && outcomes[4]["save"] == .string("saved"))
        #expect(outcomes.enumerated().allSatisfy { $0.offset == 4 || $0.element["reference"] == references[$0.offset].value })
        for index in frames.indices where index != 4 { #expect(model.manualEdits[frames[index].url] == before[index]) }
        #expect(model.manualAdjustments(for: frames[4]).exposureEV == 0.5 && model.manualAdjustments(for: frames[4]).presence.clarity == 10)
        #expect(fixture.manager.undoActionName == "Agent: Adjustments on 1 Frame")
        #expect(model.lightAdjusting == frames[1].url)
        model.endLightAdjusting(for: frames[1])
        try await model.flushManualSaves()
    }

    /// Neighbouring frames of one scene share an Auto look, so each pin has to know every stock the call sets.
    @Test func differentStocksPinEachFrameAsAutoSettlesAfterAllOfThem() async throws {
        func measure(_ frame: Frame) -> FilmPreviews.MeasurementOutcome {
            guard let source = SourceStamp.of(frame.url) else { return .stopped }
            let level = Float(frame.id)
            var analysis = ExposureAnalysis(meanStops: -0.9 + 0.3 * level, validWeight: 1, grayEstimate: [0.1 + 0.06 * level, 0, -0.1 - 0.06 * level])
            analysis.histogram = (0..<ExposureAnalysis.histogramBins).map { $0 == 8 + frame.id % 5 ? 1 : 0 }
            return .measured(FrameMeasurement(analysis: analysis, source: source), nil)
        }
        func open() async throws -> (fixture: BatchEditFixture, stocks: [Stock]) {
            let fixture = try await BatchEditFixture.open(measure: measure)
            var bent = LUT3D.identity(size: 17)
            bent.values = bent.values.map { pow(max(0, min(1, $0)), 0.75) }
            func stock(_ id: String, _ negative: LUT3D, _ exposure: Float) -> Stock {
                Stock(id: id, displayName: id, status: "synthetic", boxSpeed: 400, densityRange: 1.5,
                      exposurePerUnit: SIMD3(repeating: exposure), negative: negative, print: LUT3D.identity(size: 2))
            }
            let stocks = [stock("bent", bent, 0.35), stock("flat", LUT3D.identity(size: 2), 1.4)]
            installAgentTestStocks(stocks, in: fixture.model)
            for frame in fixture.frames { fixture.model.descriptors[frame.url] = Self.sceneDescriptor(seed: frame.id < 4 ? 0 : Float(frame.id)) }
            return (fixture, stocks)
        }
        let (agent, stocks) = try await open(), (hand, _) = try await open()
        defer { agent.remove(); hand.remove() }
        func look(_ stock: Stock) throws -> AgentValue {
            let index = try #require(agent.model.installedStocks.firstIndex { $0.id == stock.id })
            let revision = try #require(AgentReferences.stockRevision(stock, renderDigest: agent.model.stockDigests[index]))
            return .object(["stock": .object(["id": .string(stock.id), "revision": .string(revision)])])
        }
        let frames = Array(agent.frames.prefix(4)), up: AgentValue = .object(["exposure": .number(0.5)])
        let alone = agent.model.printAim(for: frames[2])
        let result = try await agent.adjust([
            (agent.reference(frames[0]), ["look": look(stocks[0])]),
            (agent.reference(frames[1]), ["look": look(stocks[1]), "light": up]),
            (agent.reference(frames[2]), ["light": up]),
            (agent.reference(frames[3]), ["look": look(stocks[0]), "light": up]),
        ])
        #expect(try agent.outcomes(result).map { $0["save"] } == Array(repeating: .string("saved"), count: 4))
        #expect(frames.map { agent.model.frameControls($0).stock } == ["bent", "flat", nil, "bent"])
        #expect(agent.manager.undoActionName == "Agent: Adjustments on 4 Frames")

        for (frame, stock) in [(0, stocks[0]), (1, stocks[1]), (3, stocks[0])] {
            let index: Int = try #require(hand.model.installedStocks.firstIndex { $0.id == stock.id })
            hand.model.setStock(index, for: hand.frames[frame])
        }
        let settled = try #require(await hand.model.settledDecision())
        for index in 1...3 {
            let frame = hand.frames[index]
            try await hand.openInspector(on: frame)
            hand.model.beginLightAdjusting(for: frame)
            hand.model.moveLight(.light(.exposure), to: 0.5, for: frame)
            hand.model.endLightAdjusting(for: frame)
            let pin = try #require(agent.model.manualEdits[frames[index].url]?.baseline)
            #expect(pin.aim == settled.aims[frame.url], "frame \(index)")
            #expect(pin.stockID == agent.model.stock(for: frames[index])?.id && pin.stockID == hand.model.stock(for: frame)?.id)
            #expect(agent.model.manualEdits[frames[index].url] == hand.model.manualEdits[frame.url], "frame \(index)")
        }
        #expect(agent.model.manualEdits[frames[2].url]?.baseline.aim != alone)
        try await hand.model.flushManualSaves()

        agent.manager.undo()
        #expect(!agent.manager.canUndo)
        #expect(frames.allSatisfy { agent.model.frameControls($0).isEmpty && agent.model.manualEdits[$0.url] == nil })
        try await agent.model.flushManualSaves()
    }

    private static func sceneDescriptor(seed: Float) -> SequenceDescriptor {
        var scene = SequenceDescriptor(grid: ExposureAnalyzer.grid(pixels: [], width: 0, height: 0))
        (scene.width, scene.height) = (64, 43)
        for y in 0..<scene.height {
            for x in 0..<scene.width {
                let u = Float(x), v = Float(y), phase = seed * 1.7
                let stops = sin(u * 0.31 + phase) + 0.7 * sin(v * 0.47 + u * 0.13 + 2 * phase) + 0.5 * sin(u * 1.3 - v * 0.9 + 3 * phase)
                let level = 0.18 * exp2(stops)
                scene.rgb += [level * 1.2, level, level * 0.83]
                scene.unclipped.append(1)
                scene.detail.append(0.2 + 0.1 * abs(sin(u * 0.7 + v)))
            }
        }
        return scene
    }

    @Test func theLimitOfFramesCanEachTakeEveryGroup() async throws {
        let fixture = try await BatchEditFixture.open(count: AgentCatalogue.adjustmentBatchLimit)
        defer { fixture.remove() }
        let model = fixture.model
        let stock = try #require(model.currentStock)
        let revision = try #require(AgentReferences.stockRevision(stock, renderDigest: model.stockDigests[model.stockIndex]))
        let edits = try fixture.frames.enumerated().map { index, frame in
            let step = Double(index) / 100
            func every(_ limits: [String: Int64]) -> AgentValue { .object(limits.mapValues { _ in .number(step + 0.1) }) }
            let points: AgentValue = .array([0, 60, 128, 190, 255].map { .object(["input": .integer($0), "output": .integer($0)]) })
            let curve: AgentValue = .object(["points": points])
            return try (fixture.reference(frame), [
                "light": every(AgentCatalogue.lightLimits), "presence": every(AgentCatalogue.presenceLimits),
                "balance": every(AgentCatalogue.balanceLimits),
                "geometry": .object(["crop_to": .object([
                    "aspect": .string("3:4"), "center": .object(["x": .number(0.3 + step), "y": .number(0.5)]),
                ]), "straighten": .number(step)]),
                "curves": .object(["tone": curve, "red": curve, "green": curve, "blue": curve]),
                "lens": .object([
                    "distortion": .object(["on": .bool(true), "amount": .integer(90)]),
                    "defringe": .object(["purple_amount": .integer(3), "purple_hue": .object(["low": .integer(20), "high": .integer(60)]),
                                         "green_amount": .integer(3), "green_hue": .object(["low": .integer(20), "high": .integer(60)])]),
                    "vignetting": .object(["amount": .integer(4), "midpoint": .integer(50)]),
                ]),
                "look": .object(["stock": .object(["id": .string(stock.id), "revision": .string(revision)]), "rated_at": .integer(0),
                                 "lab_balance": .string("auto"), "grain": .string("off"), "halation": .integer(30)]),
            ] as AgentObject)
        }
        let result = try await fixture.adjust(edits, deadline: .seconds(20))
        #expect(try fixture.outcomes(result).map { $0["save"] } == Array(repeating: .string("saved"), count: edits.count))
        #expect(Set(fixture.frames.map { model.manualAdjustments(for: $0).geometry.crop.x }).count > 20)
        #expect(fixture.state.changes.count == 1)
        fixture.manager.undo()
        #expect(!fixture.manager.canUndo && fixture.frames.allSatisfy { model.manualEdits[$0.url] == nil })
        try await model.flushManualSaves()
    }
}

extension BatchEditFixture {
    func refusal(_ result: AgentToolResult) throws -> AgentToolResult {
        #expect(result.code != nil)
        let descriptor = try #require(AgentCatalogue.tools(at: .two).first { $0.name == "adjust_frames" })
        return AgentResultBuilder.build(result, for: descriptor, stage: .two)
    }

    func recordDevelop(of frame: Frame) async throws {
        try await model.flushManualSaves()
        var recipe = try #require(model.manualRecipes[frame.url])
        recipe.develops = [Recipe.Develop(date: Date(timeIntervalSince1970: 1_790_000_000), software: "Argent test", output: OutputSettings(),
                                          file: fixture.root.appendingPathComponent("\(frame.name).jpg").path, width: 1, height: 1,
                                          render: recipe.render.receipt, stockDigest: recipe.stock.digest)]
        model.manualRecipes[frame.url] = try await RecipeWriter.shared.mergeExport(recipe: recipe, for: frame, library: fixture.library)
    }
}

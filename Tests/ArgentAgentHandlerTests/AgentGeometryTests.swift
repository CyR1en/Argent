@testable import ArgentAgent
@testable import ArgentApp
import ArgentCore
import ArgentRoll
import Foundation
import Testing

@MainActor @Suite(.serialized)
struct AgentGeometryTests {
    @Test func geometryInputIsGatedByStageAndValidatedForBothTargets() throws {
        let reference: AgentValue = .object([
            "opening_id": .string("11111111-1111-4111-8111-111111111111"),
            "frame_id": .string("22222222-2222-4222-8222-222222222222"),
            "revision": .string(String(repeating: "a", count: 64)),
        ])
        let valid: AgentValue = .object(["straighten": .number(2.5)])
        let stageOne = try descriptor("adjust_frames", at: .one).inputSchema.json(at: .one)
        let stageTwo = try descriptor("adjust_frames", at: .two).inputSchema.json(at: .two)
        let stageOneArguments: AgentValue = .object([
            "reference": reference, "light": .object(["exposure": .number(0.5)]), "geometry": valid,
        ])
        let gated = MCPValidation.validate(stageOneArguments, against: stageOne)
        #expect(gated?.code == .invalidArguments && gated?.field == "arguments.geometry")

        let invalid: [(AgentObject, AgentCode, String)] = [
            (["guided_lines": convergingGuides, "quad": validQuad], .invalidArguments, "geometry"),
            (["straighten": .number(45.5)], .outOfRange, "geometry.straighten"),
            (["quarter_turns": .integer(4)], .outOfRange, "geometry.quarter_turns"),
            (["perspective": .object(["scale": .integer(49)])], .outOfRange, "geometry.perspective.scale"),
            (["crop": crop(x: 0, y: 0, width: 0.04, height: 1)], .outOfRange, "geometry.crop.width"),
            (["aspect_lock": .string("0:5")], .invalidArguments, "geometry.aspect_lock"),
        ]
        for (target, value) in ["reference": reference, "references": .array([reference])] {
            #expect(MCPValidation.validate(.object([target: value, "geometry": valid]), against: stageTwo) == nil)
            for (patch, code, field) in invalid {
                let arguments: AgentValue = .object([target: value, "geometry": .object(patch)])
                let issue = MCPValidation.validate(arguments, against: stageTwo)
                #expect(issue?.code == code, "\(target) with \(field)")
                #expect(issue?.field == "arguments.\(field)", "\(target) with \(field)")
            }
        }
    }

    @Test(arguments: [AgentStage.two, .three])
    func catalogueExamplesValidate(stage: AgentStage) throws {
        for tool in ["adjust_frames", "get_frame", "reset_frames", "paste_adjustments"] {
            _ = try MCPValidation.fixtureExample(for: descriptor(tool, at: stage), at: stage)
        }
    }

    @Test func openFrameGeometrySavesAndRoundTripsThroughUndoAndRedo() async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frame
        let reference = try fixture.reference()
        try #require(reference.revision != nil)
        let perspective: AgentObject = ["vertical": .number(-15), "horizontal": .number(4)]
        let patch: AgentObject = [
            "crop": crop(x: 0.125, y: 0.25, width: 0.5, height: 0.5), "aspect_lock": .string("4:5"),
            "quarter_turns": .integer(1), "flip_horizontal": .bool(true), "straighten": .number(-2.5),
            "perspective": .object(perspective),
        ]
        let result = try await run(.adjustFrames, ["reference": reference.value, "geometry": .object(patch)],
                                   model: model, state: fixture.state, connection: fixture.connection)
        try #require(result.code == nil)
        #expect(result.fields["outcome"] == .string("applied"))
        #expect(result.fields["save"] == .string("saved"))
        let change = try #require(fixture.state.changes.last)
        #expect(result.fields["step_id"] == .string(change.id.uuidString))
        let after = try AgentFrameReference(#require(result.fields["reference"]))
        #expect(after.openingID == reference.openingID && after.frameID == reference.frameID)
        #expect(after.revision != nil && after.revision != reference.revision)
        #expect(after == (try fixture.reference()))

        let geometry = try GeometrySettings(
            crop: .init(x: 0.125, y: 0.25, width: 0.5, height: 0.5), aspectLock: .fourByFive,
            orientation: .init(quarterTurns: 1, flipHorizontal: true), straighten: -2.5,
            perspective: .init(vertical: -15, horizontal: 4)
        )
        let expected = ManualAdjustments.identity.settingGeometry(geometry)
        #expect(model.manualAdjustments(for: frame) == expected)
        #expect(try fixture.sidecar().manual?.adjustments == expected)
        var wire = identityGeometry.merging(patch) { _, value in value }
        let defaultPerspective = try agentTestObject(identityGeometry["perspective"])
        wire["perspective"] = .object(defaultPerspective.merging(perspective) { _, value in value })
        #expect(result.fields["geometry"] == .object(wire))

        #expect(fixture.manager.undoActionName == "Agent: Geometry on 1 Frame")
        fixture.manager.undo()
        #expect(model.manualAdjustments(for: frame) == .identity)
        #expect(fixture.manager.redoActionName == "Agent: Geometry on 1 Frame")
        fixture.manager.redo()
        #expect(model.manualAdjustments(for: frame) == expected)
        try await model.flushManualSaves()
        #expect(try fixture.sidecar().manual?.adjustments == expected)
    }

    @Test(arguments: [false, true])
    func straighteningOnlyConstrainsAnImplicitCropWhenEnabled(constrain: Bool) async throws {
        let fixture = try await openRollWithRawLayout()
        defer { fixture.remove() }
        let frame = fixture.frames[0]
        try await fixture.openInspector(on: frame)
        try #require(fixture.model.manualAdjustments(for: frame).geometry == .identity)

        let result = try await run(.adjustFrames, [
            "reference": fixture.reference(frame).value,
            "geometry": .object(["straighten": .number(12), "constrain_to_image": .bool(constrain)]),
        ], in: fixture)
        try #require(result.code == nil)
        #expect(result.fields["outcome"] == .string("applied"))
        let fields = try agentTestObject(result.fields["geometry"])
        let geometry = fixture.model.manualAdjustments(for: frame).geometry
        let rect = geometry.crop
        #expect(fields["straighten"] == .number(12))
        #expect(fields["constrain_to_image"] == .bool(constrain))
        #expect(fields["crop"] == .object(["x": AgentResultBuilder.decimal(rect.x), "y": AgentResultBuilder.decimal(rect.y),
                                           "width": AgentResultBuilder.decimal(rect.width), "height": AgentResultBuilder.decimal(rect.height)]))
        if constrain {
            #expect(rect.width < 1 || rect.height < 1)
            #expect(rect.x > 0 && rect.y > 0 && rect.x + rect.width < 1 && rect.y + rect.height < 1)
            let resolved = try ResolvedGeometry(geometry, sourceWidth: 6000, sourceHeight: 4000)
            for corner in [CGPoint.zero, CGPoint(x: 1, y: 0), CGPoint(x: 1, y: 1), CGPoint(x: 0, y: 1)] {
                let source = resolved.outputToSource(corner)
                #expect(source.x > 0 && source.x < 1)
                #expect(source.y > 0 && source.y < Float(4000) / 6000)
            }
        } else {
            #expect(rect == .full)
        }
        let restored = try await run(.adjustFrames, [
            "reference": fixture.reference(frame).value,
            "geometry": .object(["straighten": .number(0)]),
        ], in: fixture)
        #expect(restored.code == nil)
        #expect(fixture.model.manualAdjustments(for: frame).geometry.crop == .full)
    }

    @Test func explicitCropOutsideStraightenedImageRequiresDisablingConstraint() async throws {
        let fixture = try await openRollWithRawLayout()
        defer { fixture.remove() }
        let frame = fixture.frames[0]
        let seed = try await fixture.adjust([fixture.reference(frame)], ["light": .object(["exposure": .number(0.5)])])
        try requireApplied(seed)
        try await fixture.openInspector(on: frame)
        let before = try #require(fixture.model.manualEdits[frame.url])
        let reference = try fixture.reference(frame)
        let sidecarURL = RecipeStore.besideRaw(frame.url)
        let committedRecipe = try Data(contentsOf: sidecarURL)

        var patch: AgentObject = ["crop": crop(x: 0, y: 0, width: 1, height: 1), "straighten": .number(15)]
        let refused = try await run(.adjustFrames, ["reference": reference.value, "geometry": .object(patch)], in: fixture)
        #expect(refused.code == .outOfRange)
        #expect(refused.fields["field"] == .string("arguments.geometry.crop"))
        #expect((try? agentTestString(refused.fields["next"]))?.isEmpty == false)
        #expect(fixture.model.manualEdits[frame.url] == before)
        #expect(try fixture.reference(frame) == reference)
        #expect(try Data(contentsOf: sidecarURL) == committedRecipe)

        patch["constrain_to_image"] = .bool(false)
        let applied = try await run(.adjustFrames, [
            "reference": fixture.reference(frame).value, "geometry": .object(patch),
        ], in: fixture)
        try #require(applied.code == nil)
        #expect(applied.fields["outcome"] == .string("applied"))
        #expect(applied.fields["save"] == .string("saved"))
        let saved = try Recipe.decodeStrict(Data(contentsOf: sidecarURL))
        let geometry = try #require(saved.manual?.adjustments.geometry)
        #expect(geometry.crop == .full)
        #expect(geometry.straighten == 15)
        #expect(!geometry.constrainToImage)
    }

    @Test func cropToGivesEachFrameTheLargestCropOfTheShapeNearThePoint() async throws {
        let fixture = try await openRollWithRawLayout()
        defer { fixture.remove() }
        let frame = try #require(fixture.frames.first { $0.name == "DSC00008" })
        func send(_ patch: AgentObject) async throws -> AgentObject {
            try fixture.outcomes(await fixture.adjust([fixture.reference(frame)], ["geometry": .object(patch)]))[0]
        }
        func cropTo(_ aspect: String, _ x: Double, _ y: Double = 0.5) -> AgentValue {
            .object(["aspect": .string(aspect), "center": .object(["x": .number(x), "y": .number(y)])])
        }
        #expect(try await send(["crop_to": cropTo("3:4", 0.3)])["outcome"] == .string("applied"))
        var geometry = fixture.model.manualAdjustments(for: frame).geometry
        #expect(geometry.aspectLock == .threeByFour)
        #expect(abs(geometry.crop.x - 0.05) < 1e-6 && geometry.crop.width == 0.5 && geometry.crop.height == 1)
        let size = try agentTestObject(await readFrame(frame, in: fixture)["output_dimensions"])
        #expect(size == ["width": .integer(3000), "height": .integer(4000)])
        #expect(try await send(["crop_to": cropTo("3:4", 0.3)])["outcome"] == .string("unchanged"))

        #expect(try await send(["straighten": .number(-1.31), "crop_to": cropTo("3:4", 0.95)])["outcome"] == .string("applied"))
        geometry = fixture.model.manualAdjustments(for: frame).geometry
        let resolved = try ResolvedGeometry(geometry, sourceWidth: 6000, sourceHeight: 4000)
        #expect(resolved.containsCrop(geometry.crop) && geometry.crop.x + geometry.crop.width > 0.97)
        #expect(abs(Double(resolved.outputWidth) / Double(resolved.outputHeight) - 0.75) < 1e-3)

        let held = geometry
        let thin = try await send(["crop_to": cropTo("90:1", 0.5)])
        #expect(thin["code"] == .string("invalid_arguments") && thin["field"] == .string("arguments.geometry.crop_to"))
        #expect(thin["next"] == .string(AgentResultBuilder.RefusalAdvice.cropShapeDoesNotFit.rawValue))
        for other in ["crop": crop(x: 0, y: 0, width: 1, height: 1), "aspect_lock": .string("3:4")] {
            let both = try await fixture.adjust([fixture.reference(frame)],
                                                ["geometry": .object(["crop_to": cropTo("3:4", 0.5), other.key: other.value])])
            #expect(both.code == .invalidArguments && both.fields["field"] == .string("arguments.geometry"))
        }
        let free = try await fixture.adjust([fixture.reference(frame)], ["geometry": .object(["crop_to": cropTo("free", 0.5)])])
        #expect(free.fields["field"] == .string("arguments.geometry.crop_to.aspect"))
        #expect(fixture.model.manualAdjustments(for: frame).geometry == held)
    }

    /// In the inspector the crop always has the ratio it is locked to, so later edits by hand keep its shape.
    @Test func aCropOfAnotherShapeFreesTheRatioAndTheNextEditKeepsIt() async throws {
        let fixture = try await openRollWithRawLayout()
        defer { fixture.remove() }
        let frame = try #require(fixture.frames.first { $0.name == "DSC00008" })
        func send(_ patch: AgentObject) async throws -> GeometrySettings {
            try requireApplied(await fixture.adjust([fixture.reference(frame)], ["geometry": .object(patch)]))
            return fixture.model.manualAdjustments(for: frame).geometry
        }
        func shape(_ geometry: GeometrySettings) throws -> Double {
            let size = try ResolvedGeometry(geometry, sourceWidth: 6000, sourceHeight: 4000)
            return Double(size.outputWidth) / Double(size.outputHeight)
        }

        #expect(try await send(["crop": crop(x: 0.25, y: 0.25, width: 0.5, height: 0.5)]).aspectLock == .original)
        #expect(try await send(["crop": crop(x: 0.25, y: 0.25, width: 0.533, height: 0.53)]).aspectLock == .original)
        let portrait = try await send(["crop": crop(x: 0.3, y: 0, width: 0.4, height: 1)])
        #expect(portrait.aspectLock == .free)
        #expect(try shape(portrait) == 0.6)
        let corrected = try await send(["perspective": .object(["vertical": .number(3)])])
        #expect(corrected.aspectLock == .free && corrected.crop != portrait.crop)
        #expect(abs(try shape(corrected) - 0.6) < 1e-3)
        let whole = try await send(["crop": crop(x: 0, y: 0, width: 1, height: 1), "constrain_to_image": .bool(false),
                                    "perspective": .object(["vertical": .number(0)])])
        #expect(whole.settingConstrainToImage(true) == .identity)
        #expect(try await send(["constrain_to_image": .bool(true)]) == .identity)

        #expect(try await send(["crop": crop(x: 0.3, y: 0.3, width: 0.4, height: 0.4), "aspect_lock": .string("4:5")]).aspectLock == .fourByFive)
        // 4:5 of this picture, as near as two decimals come to it.
        #expect(try await send(["crop": crop(x: 0.3, y: 0.3, width: 0.29, height: 0.55)]).aspectLock == .fourByFive)
        #expect(try await send(["crop": crop(x: 0.3, y: 0.3, width: 0.4, height: 0.6)]).aspectLock == .free)
    }

    @Test(arguments: [false, true])
    func aRatioAloneReshapesTheCropAsTheInspectorDoes(turned: Bool) async throws {
        let agent = try await openRollWithRawLayout(), hand = try await openRollWithRawLayout()
        defer { agent.remove(); hand.remove() }
        let frame = try #require(agent.frames.first { $0.name == "DSC00008" })
        let inspected = try #require(hand.frames.first { $0.name == "DSC00008" })
        try await hand.openInspector(on: inspected)
        var start: AgentObject = ["crop": crop(x: 0.1, y: 0.2, width: 0.6, height: 0.6), "straighten": .number(4)]
        if turned { start["quarter_turns"] = .integer(1) }
        for (fixture, frame) in [(agent, frame), (hand, inspected)] {
            try requireApplied(await fixture.adjust([fixture.reference(frame)], ["geometry": .object(start)]))
        }

        let ratios: [(String, GeometrySettings.AspectRatio)] = [
            ("4:5", .fourByFive), ("16:9", .custom(width: 16, height: 9)), ("free", .free), ("1:1", .custom(width: 1, height: 1)), ("original", .original),
        ]
        for (name, ratio) in ratios {
            try requireApplied(await agent.adjust([agent.reference(frame)], ["geometry": .object(["aspect_lock": .string(name)])]))
            hand.model.setCropAspectLock(ratio, for: inspected)
            #expect(hand.model.cropEditor.validationMessage == nil)
            let made = agent.model.manualAdjustments(for: frame).geometry
            #expect(made == hand.model.geometrySettings(for: inspected) && made.aspectLock == ratio, "\(name)")
        }
        let held = agent.model.manualAdjustments(for: frame).geometry
        let thin = try agent.outcomes(await agent.adjust([agent.reference(frame)], ["geometry": .object(["aspect_lock": .string("90:1")])]))[0]
        #expect(thin["code"] == .string("invalid_arguments") && thin["field"] == .string("arguments.geometry.aspect_lock"))
        #expect(thin["next"] == .string(AgentResultBuilder.RefusalAdvice.cropShapeDoesNotFit.rawValue))
        #expect(agent.model.manualAdjustments(for: frame).geometry == held)
    }

    /// A straightened crop remembers the framing it came from, and by hand both controls go back to that.
    @Test(arguments: ["1:1", "4:5", "free"])
    func aRatioSentWithAnAngleIsTheTwoMadeByHand(name: String) async throws {
        let agent = try await openRollWithRawLayout(), hand = try await openRollWithRawLayout()
        defer { agent.remove(); hand.remove() }
        let frame = try #require(agent.frames.first { $0.name == "DSC00008" })
        let inspected = try #require(hand.frames.first { $0.name == "DSC00008" })
        try await hand.openInspector(on: inspected)
        let ratio = try #require(AgentGeometryCodec.parseAspectLock(name))
        for (fixture, frame) in [(agent, frame), (hand, inspected)] {
            try requireApplied(await fixture.adjust([fixture.reference(frame)], ["geometry": .object(["straighten": .number(5)])]))
        }

        for angle in [Float(0), 2] {
            try requireApplied(await agent.adjust([agent.reference(frame)], ["geometry": .object([
                "straighten": .number(Double(angle)), "aspect_lock": .string(name),
            ])]))
            hand.model.moveGeometrySlider(.straighten, to: angle, for: inspected)
            hand.model.setCropAspectLock(ratio, for: inspected)
            #expect(hand.model.cropEditor.validationMessage == nil)
            #expect(agent.model.manualAdjustments(for: frame).geometry == hand.model.geometrySettings(for: inspected), "\(angle)")
        }
    }

    @Test func cropOnlyEditCannotExtendPastCommittedStraighten() async throws {
        let fixture = try await openRollWithRawLayout()
        defer { fixture.remove() }
        let frame = fixture.frames[0]
        try await fixture.openInspector(on: frame)
        let patch: AgentObject = [
            "crop": crop(x: 0.25, y: 0.25, width: 0.5, height: 0.5), "straighten": .number(15),
            "aspect_lock": .string("4:5"), "constrain_to_image": .bool(true),
        ]
        let applied = try await run(.adjustFrames, [
            "reference": fixture.reference(frame).value, "geometry": .object(patch),
        ], in: fixture)
        try #require(applied.code == nil)
        #expect(applied.fields["outcome"] == .string("applied"))
        #expect(applied.fields["save"] == .string("saved"))
        let before = try #require(fixture.model.manualEdits[frame.url])
        let requested = try GeometrySettings.CropRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        #expect(before.adjustments.geometry.crop == requested)
        #expect(before.adjustments.geometry.straighten == 15)
        #expect(before.adjustments.geometry.constrainToImage)

        let refused = try await run(.adjustFrames, [
            "reference": fixture.reference(frame).value,
            "geometry": .object(["crop": crop(x: 0, y: 0, width: 1, height: 1)]),
        ], in: fixture)
        #expect(refused.code == .outOfRange)
        #expect(refused.fields["field"] == .string("arguments.geometry.crop"))
        #expect(fixture.model.manualEdits[frame.url] == before)
    }

    @Test func theTurnsOwnFitSentBackIsUnchangedAndACropSentWithItsAngleIsKept() async throws {
        let fixture = try await openRollWithRawLayout()
        defer { fixture.remove() }
        let frame = fixture.frames[0]
        try await fixture.openInspector(on: frame)
        func geometry() -> GeometrySettings { fixture.model.manualAdjustments(for: frame).geometry }
        func send(_ patch: AgentObject, outcome: String = "applied") async throws {
            let result = try await run(.adjustFrames, ["reference": fixture.reference(frame).value, "geometry": .object(patch)], in: fixture)
            try #require(result.code == nil)
            #expect(result.fields["outcome"] == .string(outcome))
        }
        try await send(["straighten": .number(12)])
        let fitted = geometry()
        #expect(fitted.straightenReference == .full && !fitted.crop.isFull)
        let own = crop(x: Double(fitted.crop.x), y: Double(fitted.crop.y),
                       width: Double(fitted.crop.width), height: Double(fitted.crop.height))
        try await send(["crop": own], outcome: "unchanged")
        #expect(geometry() == fitted)
        try await send(["straighten": .number(0)])
        #expect(geometry().crop.isFull)

        try await send(["straighten": .number(12)])
        #expect(geometry() == fitted)
        try await send(["straighten": .number(0), "crop": own])
        #expect(geometry().straighten == 0 && geometry().crop == fitted.crop && geometry().straightenReference == nil)
    }

    @Test func flippingAnOffsetFrameConstrainsItsImplicitCrop() async throws {
        let fixture = try await openRollWithRawLayout()
        defer { fixture.remove() }
        let frame = fixture.frames[0]
        try await fixture.openInspector(on: frame)
        let offset = try await run(.adjustFrames, [
            "reference": fixture.reference(frame).value,
            "geometry": .object([
                "perspective": .object(["scale": .number(50), "offset_x": .number(100)]),
                "constrain_to_image": .bool(true),
            ]),
        ], in: fixture)
        try #require(offset.code == nil)
        try #require(offset.fields["outcome"] == .string("applied"))

        let flipped = try await run(.adjustFrames, [
            "reference": fixture.reference(frame).value,
            "geometry": .object(["flip_horizontal": .bool(true)]),
        ], in: fixture)
        try #require(flipped.code == nil)
        #expect(flipped.fields["outcome"] == .string("applied"))
        let updated = fixture.model.manualAdjustments(for: frame).geometry
        #expect(updated.orientation.flipHorizontal)
        let resolved = try ResolvedGeometry(updated, sourceWidth: 6000, sourceHeight: 4000, applyCrop: false)
        #expect(resolved.containsCrop(updated.crop))
    }

    @Test func repeatingOrChangingOrientationPreservesInBoundsExplicitCrop() async throws {
        let fixture = try await openRollWithRawLayout()
        defer { fixture.remove() }
        let frame = fixture.frames[0]
        try await fixture.openInspector(on: frame)
        let explicit = crop(x: 0.3, y: 0.2, width: 0.4, height: 0.6)
        let seeded = try await run(.adjustFrames, [
            "reference": fixture.reference(frame).value,
            "geometry": .object(["crop": explicit, "aspect_lock": .string("original")]),
        ], in: fixture)
        try #require(seeded.code == nil)
        let reference = try fixture.reference(frame)
        let sidecarURL = RecipeStore.besideRaw(frame.url)
        let committedRecipe = try Data(contentsOf: sidecarURL)
        let before = try #require(fixture.model.manualEdits[frame.url])

        let repeated = try await run(.adjustFrames, [
            "reference": reference.value,
            "geometry": .object(["quarter_turns": .integer(0)]),
        ], in: fixture)
        try #require(repeated.code == nil)
        #expect(fixture.model.manualEdits[frame.url] == before)
        #expect(try fixture.reference(frame) == reference)
        #expect(try Data(contentsOf: sidecarURL) == committedRecipe)

        let flipped = try await run(.adjustFrames, [
            "reference": reference.value,
            "geometry": .object(["flip_horizontal": .bool(true)]),
        ], in: fixture)
        try #require(flipped.code == nil)
        let afterFlip = fixture.model.manualAdjustments(for: frame).geometry
        #expect(afterFlip.orientation.flipHorizontal)
        #expect(afterFlip.crop == before.adjustments.geometry.settingOrientation(.init(flipHorizontal: true)).crop)
        #expect(afterFlip.crop.width == before.adjustments.geometry.crop.width)
        #expect(afterFlip.crop.height == before.adjustments.geometry.crop.height)
    }

    @Test func flippingCropOntoWarpedSourceBoundaryEnforcesSamplingMargin() async throws {
        let fixture = try await openRollWithRawLayout()
        defer { fixture.remove() }
        let frame = fixture.frames[0]
        try await fixture.openInspector(on: frame)
        let seeded = try await run(.adjustFrames, [
            "reference": fixture.reference(frame).value,
            "geometry": .object([
                "perspective": .object(["scale": .number(62.5), "offset_x": .number(25)]),
                "aspect_lock": .string("free"),
                "crop": crop(x: 0.5, y: 0.375, width: 0.1875, height: 0.25),
                "constrain_to_image": .bool(true),
            ]),
        ], in: fixture)
        try #require(seeded.code == nil)

        let flipped = try await run(.adjustFrames, [
            "reference": fixture.reference(frame).value,
            "geometry": .object(["flip_horizontal": .bool(true)]),
        ], in: fixture)
        try #require(flipped.code == nil)
        let updated = fixture.model.manualAdjustments(for: frame).geometry
        #expect(updated.orientation.flipHorizontal)
        #expect(updated.crop.x > 0.3125)
        let resolved = try ResolvedGeometry(updated, sourceWidth: 6000, sourceHeight: 4000, applyCrop: false)
        #expect(resolved.containsCrop(updated.crop))
    }

    @Test func fullHeightHorizontalShiftAndCanvasEdgeDragRoundTripThroughAgent() async throws {
        let fixture = try await openRollWithRawLayout()
        defer { fixture.remove() }
        let frame = fixture.frames[0]
        try await fixture.openInspector(on: frame)

        let shifted = try await run(.adjustFrames, [
            "reference": fixture.reference(frame).value,
            "geometry": .object([
                "perspective": .object(["offset_x": .number(25)]),
                "crop": crop(x: 0.2, y: 0, width: 0.6, height: 1),
                "constrain_to_image": .bool(true),
            ]),
        ], in: fixture)
        try #require(shifted.code == nil)
        #expect(fixture.model.manualAdjustments(for: frame).geometry.crop == (try GeometrySettings.CropRect(x: 0.2, y: 0, width: 0.6, height: 1)))

        let scaled = try GeometrySettings(
            crop: .init(x: 0.4, y: 0.4, width: 0.2, height: 0.2),
            perspective: .init(scale: 50), constrainToImage: true
        )
        let resolved = try ResolvedGeometry(scaled, sourceWidth: 6000, sourceHeight: 4000, applyCrop: false)
        let draggedCrop = CropInteraction.pannedCrop(from: scaled.crop, deltaNormalized: CGSize(width: -0.5, height: 0),
                                                     constrainCoverage: { resolved.cropCoverage($0) })
        #expect(resolved.containsCrop(draggedCrop))
        fixture.model.setGeometry(scaled.settingCrop(draggedCrop), for: frame, actionName: "Move Crop")
        try await fixture.model.flushManualSaves()

        let read = try await readFrame(frame, in: fixture)
        let readGeometry = try agentTestObject(read["geometry"])
        let readCrop = try #require(readGeometry["crop"])
        let reapplied = try await run(.adjustFrames, [
            "reference": fixture.reference(frame).value,
            "geometry": .object(["crop": readCrop]),
        ], in: fixture)
        try #require(reapplied.code == nil)
        #expect(reapplied.fields["outcome"] == .string("unchanged"))
        #expect(fixture.model.manualAdjustments(for: frame).geometry.crop == draggedCrop)

        fixture.model.setGeometry(scaled, for: frame, actionName: "Center Crop")
        try await fixture.model.flushManualSaves()
        let applied = try await run(.adjustFrames, [
            "reference": fixture.reference(frame).value,
            "geometry": .object(["crop": readCrop]),
        ], in: fixture)
        try #require(applied.code == nil)
        #expect(applied.fields["outcome"] == .string("applied"))
        #expect(fixture.model.manualAdjustments(for: frame).geometry.crop == draggedCrop)

        let switchingQuad = quad(
            topLeft: point(-0.00003, 0.3125), topRight: point(0.845, 0.375),
            bottomRight: point(0.947, 0.5525), bottomLeft: point(0.00016, 0.638)
        )
        let refusedSwitch = try await run(.adjustFrames, [
            "reference": fixture.reference(frame).value,
            "geometry": .object([
                "quad": switchingQuad, "perspective": .object(["scale": .number(100)]),
                "crop": crop(x: 0, y: 0, width: 1, height: 1),
                "constrain_to_image": .bool(true),
            ]),
        ], in: fixture)
        #expect(refusedSwitch.code == .outOfRange)
        #expect(refusedSwitch.fields["field"] == .string("arguments.geometry.crop"))

        let taperedQuad = quad(
            topLeft: point(0.2, 0), topRight: point(0.8, 0.2),
            bottomRight: point(0.8, 0.8), bottomLeft: point(0.2, 1)
        )
        let acceptedTapered = try await run(.adjustFrames, [
            "reference": fixture.reference(frame).value,
            "geometry": .object([
                "quad": taperedQuad, "perspective": .object(["scale": .number(100)]),
                "crop": crop(x: 0, y: 0, width: 1, height: 1),
                "constrain_to_image": .bool(true),
            ]),
        ], in: fixture)
        try #require(acceptedTapered.code == nil)
        #expect(fixture.model.manualAdjustments(for: frame).geometry.crop == .full)

        fixture.model.setGeometry(.identity, for: frame, actionName: "Reset Geometry")
        try await fixture.model.flushManualSaves()
        let edgeAligned = try await run(.adjustFrames, [
            "reference": fixture.reference(frame).value,
            "geometry": .object([
                "crop": crop(x: 0.15, y: 0, width: 0.85, height: 1),
                "constrain_to_image": .bool(true),
            ]),
        ], in: fixture)
        try #require(edgeAligned.code == nil)
        #expect(fixture.model.manualAdjustments(for: frame).geometry.crop == (try GeometrySettings.CropRect(x: 0.15, y: 0, width: 0.85, height: 1)))
    }

    @Test(arguments: ["guided_lines", "quad"])
    func batchWarpSerializesAndClearsOnBothFrames(field: String) async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frames = Array(fixture.frames.prefix(2))
        let before = frames.map { fixture.model.manualAdjustments(for: $0) }
        let guides = field == "guided_lines"
        let warp = guides ? convergingGuides : validQuad
        let mode = guides ? "guided" : "quad"
        let inactiveField = guides ? "quad" : "guided_lines"
        let result = try await fixture.adjust(frames.map(fixture.reference), ["geometry": .object([field: warp])])
        let outcomes = try fixture.outcomes(result)
        #expect(outcomes.count == 2)
        #expect(outcomes.allSatisfy { $0["outcome"] == .string("applied") && $0["save"] == .string("saved") })
        #expect(fixture.manager.undoActionName == "Agent: Geometry on 2 Frames")
        for frame in frames {
            let geometry = try agentTestObject(await readFrame(frame, in: fixture)["geometry"])
            #expect(geometry["warp_mode"] == .string(mode))
            #expect(geometry[field] == warp)
            #expect(geometry[inactiveField] == .null)
        }

        fixture.manager.undo()
        #expect(frames.map { fixture.model.manualAdjustments(for: $0) } == before)
        #expect(!fixture.manager.canUndo)
        fixture.manager.redo()
        try await fixture.model.flushManualSaves()

        let cleared = try await fixture.adjust(frames.map(fixture.reference), ["geometry": .object([field: .null])])
        let clearedOutcomes = try fixture.outcomes(cleared)
        #expect(clearedOutcomes.count == 2)
        #expect(clearedOutcomes.allSatisfy { $0["outcome"] == .string("applied") })
        for frame in frames {
            let geometry = try agentTestObject(await readFrame(frame, in: fixture)["geometry"])
            #expect(geometry["warp_mode"] == .string("sliders"))
            #expect(geometry["guided_lines"] == .null && geometry["quad"] == .null)
        }
    }

    @Test func invalidGeometryNamesItsFieldAndPreservesTheCommittedEdit() async throws {
        let fixture = try await openRollWithRawLayout()
        defer { fixture.remove() }
        let frame = fixture.frames[0]
        let seed = try await fixture.adjust([fixture.reference(frame)], ["light": .object(["exposure": .number(0.5)])])
        try #require(fixture.outcomes(seed).first?["outcome"] == .string("applied"))
        try await fixture.openInspector(on: frame)
        let before = try #require(fixture.model.manualEdits[frame.url])
        let reference = try fixture.reference(frame)
        let changeCount = fixture.state.changes.count
        fixture.manager.removeAllActions()

        let concave = quad(topLeft: point(0, 0), topRight: point(1, 0),
                           bottomRight: point(0.375, 0.375), bottomLeft: point(0, 1))
        let counterclockwise = quad(topLeft: point(0, 0), topRight: point(0, 1),
                                    bottomRight: point(1, 1), bottomLeft: point(1, 0))
        let collinear: AgentValue = .array([
            verticalGuide(from: point(0.25, 0.125), to: point(0.25, 0.5)),
            verticalGuide(from: point(0.25, 0.5), to: point(0.25, 0.875)),
        ])
        let horizonFold = quad(topLeft: point(0.45, 0.4), topRight: point(0.55, 0.4),
                               bottomRight: point(1, 1), bottomLeft: point(0, 1))
        let invalid = [
            ("non-convex quad", "quad", concave),
            ("counter-clockwise quad", "quad", counterclockwise),
            ("collinear guides", "guided_lines", collinear),
            ("crop outside the canvas", "crop", crop(x: 0.6, y: 0, width: 0.5, height: 1)),
            ("horizon-folding warp", "quad", horizonFold),
        ]
        for (name, field, value) in invalid {
            let result = try await run(.adjustFrames, [
                "reference": reference.value, "geometry": .object([field: value]),
            ], in: fixture)
            #expect(result.code == .invalidArguments || result.code == .outOfRange, "\(name)")
            #expect(result.fields["field"] == .string("arguments.geometry.\(field)"), "\(name)")
            #expect(try !agentTestString(result.fields["next"]).isEmpty, "\(name)")
            #expect(fixture.model.manualEdits[frame.url] == before, "\(name)")
            #expect(try fixture.reference(frame) == reference, "\(name)")
        }
        #expect(fixture.state.changes.count == changeCount && !fixture.manager.canUndo)
    }

    @Test func frameDimensionsFollowTheCropAndQuarterTurnWhenRawLayoutIsReadable() async throws {
        let fixture = try await openRollWithRawLayout()
        defer { fixture.remove() }
        let frame = fixture.frames[0], withoutLayout = fixture.frames[1]
        let identity = try await readFrame(frame, in: fixture)
        #expect(identity["geometry"] == .object(identityGeometry))
        #expect(identity["output_dimensions"] == .object(["width": .integer(6000), "height": .integer(4000)]))
        let unknown = try await readFrame(withoutLayout, in: fixture)
        #expect(unknown["geometry"] == .object(identityGeometry))
        #expect(unknown["output_dimensions"] == .null)

        let patch: AgentObject = ["quarter_turns": .integer(1), "crop": crop(x: 0.25, y: 0.25, width: 0.5, height: 0.5)]
        let result = try await fixture.adjust([fixture.reference(frame)], ["geometry": .object(patch)])
        try #require(fixture.outcomes(result).first?["outcome"] == .string("applied"))
        #expect(fixture.manager.undoActionName == "Agent: Geometry on 1 Frame")
        let changed = try await readFrame(frame, in: fixture)
        #expect(changed["geometry"] == .object(identityGeometry.merging(patch) { _, value in value }))
        #expect(changed["output_dimensions"] == .object(["width": .integer(2000), "height": .integer(3000)]))
    }

    @Test func resetGeometryPreservesTheOtherPartsAndCanBeUndone() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[0], model = fixture.model
        let seeded = try await fixture.adjust([fixture.reference(frame)], [
            "light": .object(["exposure": .number(0.5)]), "presence": .object(["clarity": .integer(20)]),
            "geometry": .object(["quarter_turns": .integer(1), "straighten": .number(5)]),
            "curves": .object(["tone": .object(["regions": .object(["darks": .integer(12)])])]),
            "lens": .object(["vignetting": .object(["amount": .integer(10)])]),
        ])
        try #require(fixture.outcomes(seeded).first?["outcome"] == .string("applied"))
        var before = try #require(model.manualEdits[frame.url])
        #expect(before.adjustments.geometry.orientation.quarterTurns == 1 && before.adjustments.geometry.straighten == 5)
        let mask = Mask(components: [MaskComponent(shape: .linear(.init(full: .init(x: 0, y: 0), zero: .init(x: 1, y: 1))))])
        let side = RemovalPatch.leastWorkingSide, pixels = side * side
        let patch = try RemovalPatch(box: .init(x: 0, y: 0, width: side, height: side), width: side, height: side,
                                     rgb: Array(repeating: 0.18, count: pixels * 3),
                                     objectAlpha: Array(repeating: 255, count: pixels),
                                     effectsAlpha: Array(repeating: 255, count: pixels))
        let removal = try Removal(patch: PatchStore(library: model.recipeLibrary).store(patch))
        before.adjustments = try before.adjustments.settingMasks(MaskSet(masks: [mask])).settingRemovals([removal])
        model.manualEdits[frame.url] = before
        model.recordAgentFrameChange(for: frame)

        let result = try await run(.resetFrames, [
            "references": .array([fixture.reference(frame).value]), "mode": .string("part"), "part": .string("geometry"),
        ], in: fixture)
        try requireApplied(result)
        let after = model.manualAdjustments(for: frame)
        #expect(after.geometry == .identity)
        #expect(after.exposureEV == 0.5 && after.presence.clarity == 20)
        #expect(after == before.adjustments.settingGeometry(.identity))
        #expect(model.manualEdits[frame.url]?.baseline == before.baseline)
        #expect(fixture.manager.undoActionName == "Agent: Reset Geometry")
        fixture.manager.undo()
        #expect(model.manualEdits[frame.url] == before)
        try await model.flushManualSaves()
    }

    @Test func pastingGeometryAlonePreservesLightAndPinAndPastingAllCanClearGeometry() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let source = fixture.frames[0], target = fixture.frames[1], identity = fixture.frames[2]
        let model = fixture.model
        let seeded = try await fixture.adjust([fixture.reference(source)], [
            "light": .object(["exposure": .number(0.75)]), "geometry": .object(["quarter_turns": .integer(1)]),
        ])
        try #require(fixture.outcomes(seeded).first?["outcome"] == .string("applied"))
        let targetSeed = try await fixture.adjust([fixture.reference(target)], ["light": .object(["exposure": .number(0.25)])])
        try #require(fixture.outcomes(targetSeed).first?["outcome"] == .string("applied"))
        let before = try #require(model.manualEdits[target.url])
        let geometry = model.manualAdjustments(for: source).geometry
        try #require(geometry.orientation.quarterTurns == 1)

        let only = try await run(.pasteAdjustments, [
            "source": .object(["frame": fixture.reference(source).value]), "references": .array([fixture.reference(target).value]),
            "mode": .string("only"), "parts": .array([.string("geometry")]),
        ], in: fixture)
        try requireApplied(only)
        #expect(model.manualAdjustments(for: target) == before.adjustments.settingGeometry(geometry))
        #expect(model.manualAdjustments(for: target).exposureEV == 0.25)
        #expect(model.manualEdits[target.url]?.baseline == before.baseline)

        let all = try await run(.pasteAdjustments, [
            "source": .object(["frame": fixture.reference(identity).value]), "references": .array([fixture.reference(target).value]),
            "mode": .string("all"),
        ], in: fixture)
        try requireApplied(all)
        #expect(model.manualAdjustments(for: target).geometry == .identity)
    }

    @Test func presetPasteRefusesTheGeometryPart() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let target = fixture.frames[0]
        let preset = UserPreset(name: "Fixture preset", includedParts: [.light],
                                adjustments: try ManualAdjustments(exposureEV: 0.75))
        fixture.model.lookPresets = [preset]
        let revision = try #require(AgentReferences.presetRevision(preset))
        let result = try await run(.pasteAdjustments, [
            "source": .object(["preset": .object(["id": .string(preset.id.uuidString), "revision": .string(revision)])]),
            "references": .array([fixture.reference(target).value]), "mode": .string("only"),
            "parts": .array([.string("geometry")]),
        ], in: fixture)
        #expect(result.code == .invalidArguments)
        #expect(result.fields["field"] == .string("parts"))
        #expect(fixture.model.manualEdits[target.url] == nil && !fixture.manager.canUndo)
    }

    private func descriptor(_ tool: String, at stage: AgentStage) throws -> ToolDescriptor {
        try #require(AgentCatalogue.tools(at: stage).first { $0.name == tool })
    }

    private func run(_ handler: AgentToolHandler, _ arguments: AgentObject, in fixture: BatchEditFixture) async throws -> AgentToolResult {
        try await run(handler, arguments, model: fixture.model, state: fixture.state, connection: fixture.connection)
    }

    private func run(_ handler: AgentToolHandler, _ arguments: AgentObject,
                     model: RollModel, state: AgentState, connection: UUID) async throws -> AgentToolResult {
        let context = try AgentToolContext(model: model, state: state, connectionID: connection,
            openingID: #require(state.references.synchronize(with: model)), stage: .two,
            deadline: .now + .seconds(4), checkAccess: { _ in }, reportProgress: { _, _ in })
        let result = try await handler.run(AgentCall(tool: handler.name, arguments: arguments), context)
        return try AgentResultBuilder.build(result, for: descriptor(handler.name, at: .two), stage: .two)
    }

    private func readFrame(_ frame: Frame, in fixture: BatchEditFixture) async throws -> AgentObject {
        let reference = try #require(fixture.state.references.reference(for: frame, in: fixture.model))
        let result = try await run(.getFrame, ["reference": reference.value], in: fixture)
        try #require(result.code == nil)
        return result.fields
    }

    private func requireApplied(_ result: AgentToolResult) throws {
        try #require(result.code == nil)
        guard case .array(let outcomes)? = result.fields["outcomes"] else { throw AgentCode.internalError }
        try #require(outcomes.count == 1)
        let row = try agentTestObject(outcomes.first)
        try #require(row["outcome"] == .string("applied"))
        #expect(row["save"] == .string("saved"))
    }

    private var identityGeometry: AgentObject {
        [
            "crop": crop(x: 0, y: 0, width: 1, height: 1), "aspect_lock": .string("original"),
            "quarter_turns": .integer(0), "flip_horizontal": .bool(false), "flip_vertical": .bool(false),
            "straighten": .number(0), "constrain_to_image": .bool(true),
            "perspective": .object([
                "vertical": .number(0), "horizontal": .number(0), "aspect": .number(0),
                "scale": .number(100), "offset_x": .number(0), "offset_y": .number(0),
            ]),
            "warp_mode": .string("sliders"), "guided_lines": .null, "quad": .null,
        ]
    }

    private var convergingGuides: AgentValue {
        .array([
            verticalGuide(from: point(0.2, 0.1), to: point(0.22, 0.9)),
            verticalGuide(from: point(0.8, 0.1), to: point(0.78, 0.9)),
        ])
    }

    private var validQuad: AgentValue {
        quad(topLeft: point(0.125, 0.125), topRight: point(0.875, 0.125),
             bottomRight: point(0.9375, 0.875), bottomLeft: point(0.0625, 0.875))
    }

    private func verticalGuide(from start: AgentValue, to end: AgentValue) -> AgentValue {
        .object(["axis": .string("vertical"), "start": start, "end": end])
    }

    private func point(_ x: Float, _ y: Float) -> AgentValue {
        .object(["x": AgentResultBuilder.decimal(x), "y": AgentResultBuilder.decimal(y)])
    }

    private func quad(topLeft: AgentValue, topRight: AgentValue, bottomRight: AgentValue, bottomLeft: AgentValue) -> AgentValue {
        .object(["top_left": topLeft, "top_right": topRight, "bottom_right": bottomRight, "bottom_left": bottomLeft])
    }

    private func crop(x: Double, y: Double, width: Double, height: Double) -> AgentValue {
        .object(["x": .number(x), "y": .number(y), "width": .number(width), "height": .number(height)])
    }

    private func openRollWithRawLayout() async throws -> BatchEditFixture {
        try await BatchEditFixture.open { fixture in
            let url = fixture.roll.appendingPathComponent("DSC00008.ARW")
            func u16(_ value: UInt16) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
            func u32(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
            func entry(_ tag: UInt16, _ type: UInt16, _ value: UInt32) -> Data {
                u16(tag) + u16(type) + u32(1) + u32(value)
            }
            var raw = try Data(contentsOf: url)
            let exifPointer = raw.subdata(in: 18..<22)
            let rawIFD = UInt32(raw.count)
            raw += u16(4) + entry(0x0100, 4, 6000) + entry(0x0101, 4, 4000)
            raw += entry(0x0103, 3, 1) + entry(0x0106, 3, 32803) + u32(0)
            let mainIFD = UInt32(raw.count)
            raw += u16(2) + entry(0x014A, 4, rawIFD) + u16(0x8769) + u16(4) + u32(1) + exifPointer + u32(0)
            raw.replaceSubrange(4..<8, with: u32(mainIFD))
            try raw.write(to: url)
        }
    }
}

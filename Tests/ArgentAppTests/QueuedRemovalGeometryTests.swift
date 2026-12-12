import ArgentCore
import ArgentRoll
import Foundation
import Testing
@testable import ArgentApp

@MainActor @Suite struct QueuedRemovalGeometryTests {
    @Test func aQueuedRemovalCannotCropAReplacementRaw() async throws {
        let fixture = try await RemoveFixture()
        let model = fixture.model, frame = fixture.frame
        defer {
            model.cancelRemovals(on: frame.url)
            fixture.close()
        }
        let steps = try GeometryRemovalSteps(fake: fixture.steps)
        model.removalRuns.steps = steps
        model.removeObject(on: frame)
        await steps.gate.arrived(1)
        model.removeObject(on: frame)
        try #require(fixture.rows.last?.caption == .queued)
        try Data(contentsOf: frame.url).write(to: frame.url, options: .atomic)
        steps.gate.release()
        await model.removalsSettled()
        #expect(fixture.steps.crops.count == 1)
        #expect(fixture.removals.isEmpty)
    }

    @Test func aQueuedRemovalKeepsTheGeometryAtReturn() async throws {
        let fixture = try await RemoveFixture()
        let model = fixture.model, frame = fixture.frame
        defer {
            model.cancelRemovals(on: frame.url)
            fixture.close()
        }
        let steps = try GeometryRemovalSteps(fake: fixture.steps)
        model.removalRuns.steps = steps

        model.removeObject(on: frame)
        await steps.gate.arrived(1)

        model.paintRemoval([CGPoint(x: 0.08, y: 0.1)], on: frame)
        let selection = try #require(model.remove.selection.coverage?.selection)
        let lens = model.lensSettings(for: frame)
        try #require(lens.distortion.isOn)
        let drawn = try await steps.frame(frame, lens: lens)
        let flat = try await steps.frame(frame, lens: lens.settingDistortion(isOn: false))
        let expected = try steps.plan(selection, on: drawn).box
        let shifted = try steps.plan(selection, on: flat).box
        try #require(expected != shifted, "the corner selection lands on different decode pixels with distortion off")

        model.commitRemoval(on: frame)
        try #require(fixture.rows.last?.caption == .queued)
        model.removeTabHidden()
        fixture.undo.beginUndoGrouping()
        model.setDistortion(false, for: frame)
        fixture.undo.endUndoGrouping()
        try #require(!model.lensSettings(for: frame).distortion.isOn)
        #expect(fixture.removals.isEmpty)

        steps.gate.release()
        await model.removalsSettled()

        let removals = fixture.removals
        try #require(removals.count == 2)
        let patch = try steps.load(removals[1].patch)
        #expect(patch.box == expected, "the stored patch lands where the selection was drawn")
        #expect(fixture.steps.crops.last?.removals == [removals[0].id], "the crop includes the removal that finished while this one waited")
        #expect(!model.lensSettings(for: frame).distortion.isOn)
    }
}

/// Plans against a synthetic lens warp, and uses the fake engine and patch store for the rest of the job.
private struct GeometryRemovalSteps: RemovalSteps {
    let fake: FakeRemovalSteps
    let gate = RunGate()
    let warped: LensGeometry

    init(fake: FakeRemovalSteps) throws {
        self.fake = fake
        let table = try RadialTable(knots: (0...15).map { 1 - 0.05 * pow(Double($0) / 15, 2) })
        warped = try LensGeometry(table: table, scale: 0.98)
    }

    func frame(_ frame: Frame, lens: LensSettings) async throws -> RemovalFrame {
        RemovalFrame(width: FakeRemovalSteps.frame.width, height: FakeRemovalSteps.frame.height, geometry: geometry(for: frame, lens: lens))
    }

    func plan(_ selection: RemovalPipeline.Selection, on frame: RemovalFrame) throws -> RemovalPipeline.Plan {
        try RemovalPipeline.plan(selection, geometry: frame.geometry, frameWidth: frame.width, frameHeight: frame.height)
    }

    func plan(retrying patch: RemovalPatch, on frame: RemovalFrame) throws -> RemovalPipeline.Plan {
        try fake.plan(retrying: patch, on: frame)
    }

    func crop(_ frame: Frame, matching stamp: SourceStamp, lens: LensSettings, box: RemovalPatch.Box) async throws -> RemovalPipeline.Crop {
        try await fake.crop(frame, matching: stamp, lens: lens, box: box)
    }

    func prepare(_ crop: RemovalPipeline.Crop, plan: RemovalPipeline.Plan, steps: Int, guidance: Float, seed: UInt64) throws -> RemovalPipeline.Prepared {
        try fake.prepare(crop, plan: plan, steps: steps, guidance: guidance, seed: seed)
    }

    func run(_ job: RemovalJob, progress: @escaping @Sendable (RemovalQueue.Progress) async -> Void) async throws -> RemovalOutput {
        if fake.runs.isEmpty { try await gate.hold() }
        return try await fake.run(job, progress: progress)
    }

    func finish(_ output: RemovalOutput, prepared: RemovalPipeline.Prepared, faces: [FaceMeasure]) throws -> RemovalPatch {
        try fake.finish(output, prepared: prepared, faces: faces)
    }

    func store(_ patch: RemovalPatch) throws -> PatchRef { try fake.store(patch) }
    func load(_ ref: PatchRef) throws -> RemovalPatch { try fake.load(ref) }
    func snapAvailability() async -> ObjectSelector.Availability { await fake.snapAvailability() }

    func snap(_ prompt: ObjectSelector.Prompt, excluded: [CGPoint], on frame: Frame, lens: LensSettings) async throws -> RemovalPipeline.Selection {
        try await fake.snap(prompt, excluded: excluded, on: frame, lens: lens)
    }

    func decoder(for frame: Frame) -> String? { fake.decoder(for: frame) }
    func geometry(for frame: Frame, lens: LensSettings) -> LensGeometry? { lens.distortion.isOn ? warped : nil }
    var engineState: RemovalEngineState { fake.engineState }
    func noteUse() { fake.noteUse() }
    func developWillStart() async { await fake.developWillStart() }
    func developDidEnd() { fake.developDidEnd() }
}

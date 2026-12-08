import ArgentCore
import ArgentRoll
import Foundation
import Testing
@testable import ArgentApp

/// Each frame's output gamut mapping in the app (`RollModel.outputGamut(for:)`, by `Recipe.outputGamut(of:)`). A frame
/// whose recipe a build before the mapping saved keeps the clip, and a frame without a recipe takes the current mapping. Its
/// pictures are made with that mapping, and its saves and develops record it, so a develop prints what the sheet shows.
@MainActor @Suite(.serialized) struct OutputGamutStateTests {
    /// Writes the recipe a build before the mapping saved for each of `indices`: no mapping, below version 27.
    private static func writeRecipesFromBefore(_ fixture: AutoDecisionStateTests.Fixture, _ indices: Range<Int>) throws {
        let stock = try Stock.load(from: fixture.stocks.appendingPathComponent("toy"))
        for index in indices {
            let url = fixture.raw(index)
            let frame = Frame(id: index, url: url, info: ARWFrameInfo())
            var recipe = Recipe(frame: frame, byteCount: RecipeStore.byteCount(of: url), stock: stock, stockDigest: stock.digest,
                                roll: RollControls(), own: FrameControls())
            recipe.raw.sha256 = try SourceDigests.shared.digest(of: url).sha256
            #expect(recipe.render.outputGamut == nil && recipe.requiredVersion < 27)
            try RecipeStore.write(recipe, for: frame, library: fixture.library)
        }
    }

    /// A develop over a recipe the session holds none of, as one a share failed to read for a moment, reads the frame's
    /// sidecar and keeps the clip it records (`Recipe.outputGamut(of:)`), so the old frame's look does not change.
    @Test func aDevelopKeepsTheClipOfARecipeTheSessionHasNotRead() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            try Self.writeRecipesFromBefore(fixture, 0..<1)
            let model = fixture.model(), gate = MeasurementGate()
            var captured: [RollDeveloper.Job] = []
            model.observeDevelopJobs = { jobs in
                captured = jobs
                // Stopped before any frame: a develop run to its end needs the app's bundle.
                model.stopDevelop()
            }
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frames = try #require(model.roll?.frames)
            gate.openAll(frames)
            _ = try #require(await model.settledDecision())
            model.manualRecipes[frames[0].url] = nil
            #expect(model.outputGamut(for: frames[0]) == .current)
            model.startDevelop(to: fixture.folder.appendingPathComponent("Export"))
            await model.developTask?.value
            let job = try #require(captured.first { $0.frame.url == frames[0].url })
            #expect(job.recipe.render.outputGamut == nil && job.recipe.requiredVersion < 27)
        }
    }

    @Test func eachFramePrintsWithItsOwnMappingOnTheSheetAndInItsDevelop() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            try Self.writeRecipesFromBefore(fixture, 0..<2)
            let model = fixture.model(), gate = MeasurementGate()
            var captured: [RollDeveloper.Job] = []
            model.observeDevelopJobs = { jobs in
                captured = jobs
                // Stopped before any frame: a develop run to its end needs the app's bundle.
                model.stopDevelop()
            }
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frames = try #require(model.roll?.frames)
            try #require(frames.count == AutoDecisionStateTests.names.count)
            let stock = model.stockIndex
            for (index, frame) in frames.enumerated() {
                let expected: OutputGamut = index < 2 ? .clip : .current
                #expect(model.outputGamut(for: frame) == expected, "\(frame.name)")
                #expect(model.settings(for: frame, stock: stock).outputGamut == expected, "\(frame.name)")
            }

            gate.openAll(frames)
            _ = try #require(await model.settledDecision())
            model.startDevelop(to: fixture.folder.appendingPathComponent("Export"))
            await model.developTask?.value
            try #require(captured.count == frames.count)
            for job in captured {
                let index = try #require(frames.firstIndex { $0.url == job.frame.url })
                // The develop prints what the sheet shows, its mapping included.
                let preview = Recipe.Render(settings: model.settings(for: job.frame, stock: stock), grain: model.output.grain)
                #expect(job.recipe.render == preview, "\(job.frame.name)")
                if index < 2 {
                    #expect(job.recipe.render.outputGamut == nil && job.recipe.requiredVersion < 27, "\(job.frame.name)")
                } else {
                    #expect(job.recipe.render.outputGamut == OutputGamut.currentVersion && job.recipe.version == 27, "\(job.frame.name)")
                }
            }
        }
    }

    @Test func aSaveRecordsTheMappingTheFrameIsShownWith() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            try Self.writeRecipesFromBefore(fixture, 0..<1)
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frames = try #require(model.roll?.frames)
            gate.openAll(frames)
            _ = try #require(await model.settledDecision())
            for frame in [frames[0], frames[2]] {
                let verified = try SourceDigests.shared.digest(of: frame.url)
                let pin = AutomaticBaseline(sourceSHA256: verified.sha256, stockID: "toy", stockDigest: "digest", controls: .init(),
                                            aim: PrintAim(), analysisVersion: ExposureAnalysis.currentVersion,
                                            baseRender: Recipe.Render(settings: DevelopSettings(), grain: .off))
                model.manualEdits[frame.url] = ManualEdit(adjustments: try ManualAdjustments(exposureEV: 0.5), baseline: pin)
                model.saveManualFrame(frame)
            }
            try await model.flushManualSaves()
            let before = try #require(try await RecipeWriter.shared.load(for: frames[0], library: fixture.library))
            let new = try #require(try await RecipeWriter.shared.load(for: frames[2], library: fixture.library))
            #expect(before.manual != nil && before.render.outputGamut == nil && before.requiredVersion < 27)
            #expect(new.manual != nil && new.render.outputGamut == OutputGamut.currentVersion && new.version == 27)
            // Saved, each frame keeps the mapping its pictures had.
            #expect(model.outputGamut(for: frames[0]) == .clip && model.outputGamut(for: frames[2]) == .current)
        }
    }
}

extension Recipe {
    /// The version a recipe of a frame new to the app would require without the output gamut mapping it records, which
    /// alone requires v27: what the rest of the recipe requires, as a test from before the mapping counted it.
    var versionWithoutTheMapping: Int {
        var clipped = self
        clipped.render.outputGamut = nil
        return clipped.requiredVersion
    }
}

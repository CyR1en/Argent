import ArgentCore
import ArgentRoll
import Foundation
import Testing
@testable import ArgentApp

@MainActor @Suite(.serialized) struct HeldGestureLifecycleTests {
    enum Transition: String, CaseIterable { case quit, openAnotherRoll }

    @Test(arguments: Transition.allCases)
    func aHeldDragSavesTheLastPrintedValues(_ transition: Transition) async throws {
        try await withRolls { model, frame, other in
            let before = try #require(model.manualEdits[frame.url])
            let expected = try ManualAdjustments(exposureEV: 1.25, presence: Presence([.clarity: 35]))
            model.beginLightAdjusting(for: frame)
            model.moveLight(.light(.exposure), to: 1.25, for: frame)
            model.moveLight(.presence(.clarity), to: 35, for: frame)
            try #require(model.printedEdit(for: frame)?.adjustments == expected)
            try #require(model.manualEdits[frame.url] == before)

            switch transition {
            case .quit:
                model.isQuitting = true
                model.moveLight(.light(.exposure), to: 2, for: frame)
                model.setManualAdjustments(try ManualAdjustments(exposureEV: 3), for: frame)
                #expect(model.printedEdit(for: frame)?.adjustments == expected)
                await model.finishWritesForQuit()
                #expect(await model.saveAdjustmentsForQuit())
                #expect(model.printedLight == nil)
            case .openAnotherRoll:
                await model.open(other)
                try #require(model.roll?.folder.canonicalPath == other.canonicalPath)
            }

            let saved = try #require(try await RecipeWriter.shared.load(for: frame, library: model.recipeLibrary))
            #expect(saved.manual?.adjustments == expected)
            #expect(saved.manual?.baseline == before.baseline)
        }
    }

    @Test func aChangedRawCannotTakeTheHeldValues() async throws {
        try await withRolls { model, frame, _ in
            let before = try #require(model.manualEdits[frame.url])
            model.beginLightAdjusting(for: frame)
            model.moveLight(.light(.exposure), to: 1.25, for: frame)
            try #require(model.printedEdit(for: frame)?.adjustments.exposureEV == 1.25)

            try writeHeader(to: frame.url, iso: 400)
            model.isQuitting = true
            model.endLightAdjusting(for: frame)

            #expect(model.manualEdits[frame.url] == before)
            #expect(model.printedEdit(for: frame)?.adjustments.exposureEV == 1.25)
            model.cancelManualGesture(for: frame)
            #expect(model.printedEdit(for: frame) == before)
        }
    }

    private func withRolls(_ body: (RollModel, Frame, URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-held-gesture-\(UUID().uuidString)")
        let roll = folder.appendingPathComponent("Roll", isDirectory: true)
        let other = folder.appendingPathComponent("Other", isDirectory: true)
        let library = folder.appendingPathComponent("Library", isDirectory: true)
        let stocks = folder.appendingPathComponent("Stocks", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for directory in [roll, other, library] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try writeHeader(to: roll.appendingPathComponent("DSC1.ARW"), iso: 100)
        try writeHeader(to: other.appendingPathComponent("DSC1.ARW"), iso: 200)
        try AutoDecisionStateTests.writeToyStock("toy", in: stocks)
        let model = RollModel(bookmarks: BookmarkStore(file: folder.appendingPathComponent("bookmarks.json"), securityScoped: false),
                              stocksDirectory: stocks, decisions: AutoDecisionStore(library: library), flagStore: FlagStore(library: library),
                              recipeLibrary: library, previewCache: folder.appendingPathComponent("Linear Previews"), digestsFile: nil,
                              presetStore: PresetStore(folder: folder.appendingPathComponent("Presets", isDirectory: true)))
        model.askAboutUnsavedAdjustments = { _ in
            Issue.record("The held gesture could not be saved")
            return .keep
        }
        await model.open(roll)
        if let restore = model.manualRestoreTask { await restore.value }
        let frame = try #require(model.selectedFrame)
        let stock = try #require(model.currentStock)
        let verified = try SourceDigests.shared.digest(of: frame.url)
        model.manualReadySources[frame.url] = verified
        model.record(FrameMeasurement(analysis: ExposureAnalysis(meanStops: 0.3, validWeight: 1), source: verified.source), for: frame)
        let baseline = AutomaticBaseline(sourceSHA256: verified.sha256, stockID: stock.id, stockDigest: stock.digest, controls: .init(),
            aim: PrintAim(level: -0.65), analysisVersion: ExposureAnalysis.currentVersion,
            baseRender: Recipe.Render(settings: DevelopSettings(), grain: .off))
        let edit = ManualEdit(adjustments: try ManualAdjustments(exposureEV: 0.5), baseline: baseline)
        model.manualEdits[frame.url] = edit
        model.saveManualFrame(frame)
        try await model.flushManualSaves()
        let saved = try await RecipeWriter.shared.load(for: frame, library: library)
        try #require(saved?.manual == edit)
        try await body(model, frame, other)
        if let restore = model.manualRestoreTask { await restore.value }
    }

    private func writeHeader(to url: URL, iso: UInt16) throws {
        // A little-endian TIFF with one Exif IFD and an ISO tag, enough for the roll scanner.
        let bytes: [UInt8] = [
            0x49, 0x49, 42, 0, 8, 0, 0, 0,
            1, 0, 0x69, 0x87, 4, 0, 1, 0, 0, 0, 26, 0, 0, 0, 0, 0, 0, 0,
            1, 0, 0x27, 0x88, 3, 0, 1, 0, 0, 0, UInt8(truncatingIfNeeded: iso), UInt8(iso >> 8), 0, 0, 0, 0, 0, 0,
        ]
        try Data(bytes).write(to: url, options: .atomic)
    }
}

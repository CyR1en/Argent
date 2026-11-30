import AppKit
import ArgentCore
@testable import ArgentRoll
import Foundation
import Testing
@testable import ArgentApp

@MainActor @Suite(.serialized) struct BrushComponentCapTests {
    @Test(arguments: [MaskOperation.add, .subtract])
    func matchingShortcutResumesABrushAtTheComponentCap(operation: MaskOperation) async throws {
        let mask = gradientMask(components: MaskSet.maximumComponents - 1)
        try await withBench(masks: [mask]) { bench in
            let matching: MaskCommand = operation == .add ? .addBrush : .subtractBrush
            let other: MaskCommand = operation == .add ? .subtractBrush : .addBrush
            bench.editor.selection = .init(mask: mask.id, component: nil)
            bench.model.perform(matching)
            bench.click()
            let filled = try #require(bench.masks.first)
            try #require(filled.components.count == MaskSet.maximumComponents)
            bench.editor.putToolAway()
            bench.editor.selection = .init(mask: mask.id, component: filled.components.count - 1)

            bench.model.perform(other)
            #expect(bench.editor.tool == nil)
            bench.model.perform(matching)
            try #require(bench.editor.tool == .brush)
            bench.click()

            let resumed = try #require(bench.masks.first)
            #expect(resumed.id == mask.id)
            #expect(resumed.components.count == filled.components.count)
            #expect(Array(resumed.components.dropLast()) == Array(filled.components.dropLast()))
            let last = try #require(resumed.components.last)
            #expect(last.operation == operation)
            guard case .brush(let paint) = last.shape else {
                Issue.record("The selected component must still be a brush")
                return
            }
            #expect(paint.strokes.count == 2)
        }
    }

    @Test func escapeRollsBackTheSixteenthMaskAfterPressingKAgain() async throws {
        let masks = (0..<(MaskSet.maximumMasks - 1)).map { _ in gradientMask(components: 1) }
        try await withBench(masks: masks) { bench in
            let command = MaskCommand.newMask(.brush)
            try bench.expectRearmLeavesStrokeCancellable(command) {
                #expect(bench.masks.count == MaskSet.maximumMasks)
            }
        }
    }

    @Test(arguments: [MaskCommand.addBrush, .subtractBrush])
    func escapeRollsBackTheSixteenthComponentAfterPressingItsShortcutAgain(command: MaskCommand) async throws {
        let mask = gradientMask(components: MaskSet.maximumComponents - 1)
        try await withBench(masks: [mask]) { bench in
            bench.editor.selection = .init(mask: mask.id, component: nil)
            try bench.expectRearmLeavesStrokeCancellable(command) {
                #expect(bench.masks.first?.components.count == MaskSet.maximumComponents)
            }
        }
    }

    private func gradientMask(components: Int) -> Mask {
        let gradient = MaskComponent(shape: .linear(.init(full: .init(x: 0.5, y: 0), zero: .init(x: 0.5, y: 0.5))))
        return Mask(components: Array(repeating: gradient, count: components))
    }

    private func withBench(masks: [Mask], _ body: (Bench) throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-brush-cap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // A TIFF header with an EXIF IFD giving the roll reader the RAW's ISO.
        let header: [UInt8] = [
            0x49, 0x49, 42, 0, 8, 0, 0, 0,
            1, 0, 0x69, 0x87, 4, 0, 1, 0, 0, 0, 26, 0, 0, 0, 0, 0, 0, 0,
            1, 0, 0x27, 0x88, 3, 0, 1, 0, 0, 0, 100, 0, 0, 0, 0, 0, 0, 0
        ]
        try Data(header).write(to: folder.appendingPathComponent("DSC1.ARW"))
        let model = RollModel(bookmarks: BookmarkStore(file: folder.appendingPathComponent("bookmarks.json"), securityScoped: false),
                              stocksDirectory: folder, decisions: AutoDecisionStore(library: folder), flagStore: FlagStore(library: folder),
                              recipeLibrary: folder, previewCache: folder.appendingPathComponent("Linear Previews"), digestsFile: nil,
                              presetStore: PresetStore(folder: folder.appendingPathComponent("Presets", isDirectory: true)))
        await model.open(folder)
        if let restore = model.manualRestoreTask { await restore.value }
        let frame = try #require(model.roll?.frames.first)
        model.selection = frame.id
        model.openFrame()
        let verified = try SourceDigests.shared.digest(of: frame.url)
        model.manualReadySources[frame.url] = verified
        model.record(FrameMeasurement(analysis: ExposureAnalysis(meanStops: 0.3, validWeight: 1), source: verified.source), for: frame)
        let pin = AutomaticBaseline(sourceSHA256: verified.sha256, stockID: "test", stockDigest: "digest",
                                    controls: .init(), aim: PrintAim(level: -0.65, cast: .zero),
                                    analysisVersion: ExposureAnalysis.currentVersion,
                                    baseRender: Recipe.Render(settings: DevelopSettings(), grain: .off))
        let adjustments = try ManualAdjustments(exposureEV: 0.5, masks: MaskSet(masks: masks))
        model.manualEdits[frame.url] = ManualEdit(adjustments: adjustments, baseline: pin)
        let bench = try Bench(model: model, frame: frame)
        let shown = UserDefaults.standard.object(forKey: "manualInspectorShown")
        let tab = UserDefaults.standard.object(forKey: AdjustInspectorTab.storageKey)
        let settings = bench.editor.brush.settings
        defer {
            bench.editor.cancelPress()
            bench.canvas.teardown()
            bench.editor.brush.settings = settings
            UserDefaults.standard.set(shown, forKey: "manualInspectorShown")
            UserDefaults.standard.set(tab, forKey: AdjustInspectorTab.storageKey)
        }
        model.adjustTab = .masks
        model.isAdjustmentsShown = true
        bench.editor.brush.settings = .standard
        try body(bench)
    }

    @MainActor private final class Bench {
        let model: RollModel
        let frame: Frame
        let canvas: MaskCanvasView
        let undo = UndoManager()
        let geometry = FrameGeometry(area: CGSize(width: 600, height: 400),
                                     picture: CGRect(x: 0, y: 0, width: 600, height: 400), displayScale: 1)
        var editor: MaskEditor { model.maskEditor }
        var masks: [Mask] { model.masks(for: frame) }

        init(model: RollModel, frame: Frame) throws {
            self.model = model
            self.frame = frame
            canvas = MaskCanvasView(editor: model.maskEditor)
            model.maskEditor.canvas = canvas
            canvas.geometry = { [geometry] in geometry }
            editor.brush.source = try CanvasSource()
            editor.brush.runsInline = true
            model.manualUndoManager = undo
        }

        func event(_ phase: MaskCanvasEvent.Phase) {
            let point = CGPoint(x: 300, y: 100)
            editor.canvasEvent(MaskCanvasEvent(phase: phase, fractions: geometry.normalized(point), point: point,
                                               modifiers: [], clickCount: 1, time: 0))
        }

        func click() {
            undo.groupsByEvent = false
            undo.beginUndoGrouping()
            event(.press)
            event(.release)
            undo.endUndoGrouping()
        }

        func expectRearmLeavesStrokeCancellable(_ command: MaskCommand, atCapacity: () -> Void) throws {
            let before = model.manualEdits[frame.url]
            model.perform(command)
            event(.press)
            try #require(editor.brush.isPainting)
            atCapacity()

            model.perform(command)
            #expect(editor.brush.isPainting)
            #expect(editor.escape())

            #expect(model.manualEdits[frame.url] == before)
            #expect(!editor.brush.isPainting && editor.tool == .brush)
            #expect(!undo.canUndo)
        }
    }

    private final class CanvasSource: MaskBrushCanvasSource {
        let gpu: GPU
        let picture: MaskSpace
        let frame: MaskFrame

        init() throws {
            gpu = try GPU(maxIdlePoolBytes: 64 << 20)
            picture = try MaskSpace(width: 600, height: 400)
            frame = try MaskFrame(orientation: 1, width: 600, height: 400, decoder: .apple, lensCorrection: true)
        }

        func brushPicture(for frame: Frame, lens: LensSettings) -> (picture: MaskSpace, frame: MaskFrame)? { (picture, self.frame) }

        func wantFrameDecode(_ frame: Frame, lens: LensSettings, pixels: Int) {}

        func brushStrokeSession(frame: Frame, lens: LensSettings, picture: MaskSpace, mask: Mask, component: Int, settings: BrushSettings,
                                constraint: StrokeSampler.Constraint) throws -> BrushStrokeSession {
            try BrushStrokeSession(gpu: gpu, picture: picture, mask: mask, component: component, settings: settings, constraint: constraint)
        }
    }
}

import AppKit
import ArgentCore
@testable import ArgentRoll
import Testing
@testable import ArgentApp

@MainActor @Suite struct BrushTargetSelectionTests {
    @Test func choosingAnotherMaskDuringAStrokePutsTheBrushDown() async throws {
        let shown = UserDefaults.standard.object(forKey: "manualInspectorShown")
        let tab = UserDefaults.standard.object(forKey: AdjustInspectorTab.storageKey)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-brush-target-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            UserDefaults.standard.set(shown, forKey: "manualInspectorShown")
            UserDefaults.standard.set(tab, forKey: AdjustInspectorTab.storageKey)
            try? FileManager.default.removeItem(at: folder)
        }
        try writeSequenceHeader(folder.appendingPathComponent("DSC1.ARW"), captured: "2026:11:29 10:00:00", tail: Data())
        let model = RollModel(bookmarks: BookmarkStore(file: folder.appendingPathComponent("bookmarks.json"), securityScoped: false),
                              stocksDirectory: folder, decisions: AutoDecisionStore(library: folder), flagStore: FlagStore(library: folder),
                              recipeLibrary: folder, previewCache: folder.appendingPathComponent("Linear Previews"), digestsFile: nil,
                              presetStore: PresetStore(folder: folder.appendingPathComponent("Presets", isDirectory: true)))
        await model.open(folder)
        await model.manualRestoreTask?.value
        let frame = try #require(model.roll?.frames.first)
        model.selection = frame.id
        model.openFrame()
        let verified = try SourceDigests.shared.digest(of: frame.url)
        model.manualReadySources[frame.url] = verified
        model.record(FrameMeasurement(analysis: ExposureAnalysis(meanStops: 0.3, validWeight: 1), source: verified.source), for: frame)
        let baseline = AutomaticBaseline(sourceSHA256: verified.sha256, stockID: "test", stockDigest: "digest",
            controls: .init(), aim: PrintAim(level: -0.65, cast: .zero), analysisVersion: ExposureAnalysis.currentVersion,
            baseRender: Recipe.Render(settings: DevelopSettings(), grain: .off))
        model.manualEdits[frame.url] = ManualEdit(adjustments: try ManualAdjustments(exposureEV: 0.5), baseline: baseline)
        model.adjustTab = .masks
        model.isAdjustmentsShown = true

        let editor = model.maskEditor
        let canvas = MaskCanvasView(editor: editor)
        editor.canvas = canvas
        defer { canvas.teardown() }
        let size = CGSize(width: 600, height: 400)
        let geometry = FrameGeometry(area: size, picture: CGRect(origin: .zero, size: size), displayScale: 1)
        canvas.geometry = { geometry }
        editor.brush.source = try CanvasSource()
        let brushSettings = editor.brush.settings
        editor.brush.settings = .standard
        defer { editor.brush.settings = brushSettings }
        editor.brush.runsInline = true

        func mouse(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: canvas.convert(point, to: nil), modifierFlags: [], timestamp: 100,
                                           windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1,
                                           pressure: type == .leftMouseUp ? 0 : 1))
        }
        func strokes(in mask: UUID) -> [BrushStroke] {
            guard case .brush(let paint) = model.mask(mask, for: frame)?.components.first?.shape else { return [] }
            return paint.strokes
        }

        editor.arm(.linear)
        try #require(model.placeArmedGradient())
        let gradient = try #require(editor.selection?.mask)
        model.armBrush()
        canvas.mouseDown(with: try mouse(.leftMouseDown, at: CGPoint(x: 220, y: 120)))
        canvas.mouseUp(with: try mouse(.leftMouseUp, at: CGPoint(x: 260, y: 120)))
        let paintedMask = try #require(editor.selection?.mask)
        try #require(strokes(in: paintedMask).count == 1)
        try #require(editor.tool == .brush)

        canvas.mouseDown(with: try mouse(.leftMouseDown, at: CGPoint(x: 220, y: 150)))
        try #require(editor.brush.isPainting)
        model.perform(.previousMask)
        try #require(editor.selection?.mask == gradient)
        let end = CGPoint(x: 260, y: 150)
        canvas.mouseUp(with: try mouse(.leftMouseUp, at: end))
        let landed = strokes(in: paintedMask)
        #expect(landed.count == 2)
        #expect(landed.last?.points.points.last == StrokeSampler.quantized(geometry.maskPoint(end)))
        #expect(editor.selection?.mask == gradient)
        #expect(editor.tool == nil)

        canvas.mouseDown(with: try mouse(.leftMouseDown, at: CGPoint(x: 20, y: 40)))
        canvas.mouseUp(with: try mouse(.leftMouseUp, at: CGPoint(x: 40, y: 40)))
        #expect(strokes(in: paintedMask) == landed)
    }

    private final class CanvasSource: MaskBrushCanvasSource {
        private let gpu: GPU
        private let picture: MaskSpace
        private let frame: MaskFrame

        init() throws {
            gpu = try GPU(maxIdlePoolBytes: 64 << 20)
            picture = try MaskSpace(width: 600, height: 400)
            frame = try MaskFrame(orientation: 1, width: 600, height: 400, decoder: .apple, lensCorrection: true)
        }

        func brushPicture(for frame: Frame, lens: LensSettings) -> (picture: MaskSpace, frame: MaskFrame)? {
            (picture, self.frame)
        }

        func wantFrameDecode(_ frame: Frame, lens: LensSettings, pixels: Int) {}

        func brushStrokeSession(frame: Frame, lens: LensSettings, picture: MaskSpace, mask: Mask, component: Int,
                                settings: BrushSettings, constraint: StrokeSampler.Constraint) throws -> BrushStrokeSession {
            try BrushStrokeSession(gpu: gpu, picture: picture, mask: mask, component: component, settings: settings, constraint: constraint)
        }
    }
}

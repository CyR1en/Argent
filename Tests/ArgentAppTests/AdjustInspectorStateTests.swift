import AppKit
import ArgentCore
import ArgentRoll
import Foundation
import SwiftUI
import Testing
@testable import ArgentApp

/// The Adjust inspector's save line, preparation status, comparison, resets, and stored tab.
@MainActor @Suite(.serialized) struct AdjustInspectorStateTests {
    private func header(_ url: URL) throws {
        func u16(_ n: Int) -> [UInt8] { [UInt8(n & 255), UInt8(n >> 8 & 255)] }
        func u32(_ n: Int) -> [UInt8] { (0..<4).map { UInt8(n >> (8 * $0) & 255) } }
        var b: [UInt8] = [0x49, 0x49] + u16(42) + u32(8)
        b += u16(1) + u16(0x8769) + u16(4) + u32(1) + u32(26) + u32(0)
        b += u16(1) + u16(0x8827) + u16(3) + u32(1) + u16(100) + u16(0) + u32(0)
        try Data(b).write(to: url, options: .atomic)
    }

    private func fixture() async throws -> (RollModel, Frame, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-adjust-inspector-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try header(folder.appendingPathComponent("DSC1.ARW"))
        try header(folder.appendingPathComponent("DSC2.ARW"))
        let model = RollModel(bookmarks: BookmarkStore(file: folder.appendingPathComponent("bookmarks.json"), securityScoped: false),
                              stocksDirectory: folder, decisions: AutoDecisionStore(library: folder), flagStore: FlagStore(library: folder),
                              recipeLibrary: folder, previewCache: folder.appendingPathComponent("Linear Previews"), digestsFile: nil,
                              presetStore: PresetStore(folder: folder.appendingPathComponent("Presets", isDirectory: true)))
        await model.open(folder)
        if let restore = model.manualRestoreTask { await restore.value }
        return (model, try #require(model.selectedFrame), folder)
    }

    private static func frame(of view: NSView) -> NSRect { view.convert(view.bounds, to: nil) }

    /// What a row's name and its reset arrow take: the name as the row sets it (`ManualAdjustmentRow`), then the gap and the arrow.
    private static func nameWithArrow(_ title: String) -> CGFloat {
        let name = NSHostingView(rootView: Text(verbatim: title).font(Graphite.Typeface.label).lineLimit(1).fixedSize())
        name.layoutSubtreeIfNeeded()
        return name.fittingSize.width + AdjustRowMetric.nameGap + AdjustRowMetric.resetArrow
    }

    private func edit(on frame: Frame, origin: AutomaticBaseline.Origin = .auto) throws -> ManualEdit {
        let verified = try SourceDigests.shared.digest(of: frame.url)
        let pin = AutomaticBaseline(sourceSHA256: verified.sha256, stockID: "test", stockDigest: "digest",
            controls: .init(), aim: origin == .original ? PrintAim() : PrintAim(level: -0.5, cast: .zero),
            analysisVersion: ExposureAnalysis.currentVersion,
            baseRender: Recipe.Render(settings: DevelopSettings(), grain: .off), origin: origin)
        return ManualEdit(adjustments: try ManualAdjustments(exposureEV: 0.3), baseline: pin)
    }

    @Test func theSaveLineFollowsTheFramesEditAndTheWriter() async throws {
        let (model, frame, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        // Nothing of the frame's own: nothing to save.
        #expect(model.adjustSaveStatus(for: frame) == .unadjusted)
        model.manualEdits[frame.url] = try edit(on: frame)
        #expect(model.adjustSaveStatus(for: frame) == .saved)
        // A save under way anywhere in the roll reads as saving.
        model.manualSaveMessage = "Saving adjustments…"
        #expect(model.adjustSaveStatus(for: frame) == .saving)
        // A failure wins, with the writer's words, until Retry starts saving again.
        model.manualSaveMessage = "Could not save adjustments: disk full"
        model.manualSaveFailed = true
        #expect(model.adjustSaveStatus(for: frame) == .failed("Could not save adjustments: disk full"))
        model.manualSaveFailed = false
        model.manualSaveMessage = nil
        // A held edit, waiting for Reapply on a replaced raw, is still the frame's saved edit.
        model.manualEdits[frame.url] = nil
        model.heldManualEdits[frame.url] = try edit(on: frame)
        #expect(model.adjustSaveStatus(for: frame) == .saved)
    }

    @Test func preparationNamesWhatTheFrameWaitsFor() async throws {
        let (model, frame, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        // Unverified and unmeasured: a first edit from Auto waits for the roll's settled decision.
        #expect(!model.canAdjust(frame))
        #expect(model.adjustPreparation(for: frame) == (model.isBalanced ? "Preparing Auto…" : "Balancing roll…"))
        // An edit from Auto waits for Auto, not the roll; an Original for its own guards.
        model.manualEdits[frame.url] = try edit(on: frame)
        #expect(model.adjustPreparation(for: frame) == "Preparing Auto…")
        model.manualEdits[frame.url] = try edit(on: frame, origin: .original)
        #expect(model.adjustPreparation(for: frame) == "Preparing Original…")
        // An issue is shown on its own, with its action, rather than as preparation.
        model.manualPreparationErrors[frame.url] = "Could not prepare adjustments: unreadable"
        #expect(model.adjustPreparation(for: frame) == nil)
    }

    @Test func theComparisonIsNamedForTheStartingPoint() {
        // One comparison name for every tab, from the frame's starting point.
        #expect(AdjustActionText.compare(from: .auto) == "Compare to Auto")
        #expect(AdjustActionText.compare(from: .original) == "Compare to Original")
    }

    /// The foot's Reset is one menu on every focus: the focus's own resets, then the return to the starting point, named for
    /// it. Nothing is behind Option. Under Edits no focus is open, and the return is all there is.
    @Test func theResetMenuHoldsTheTabsOwnResetsThenTheStartingPoints() async throws {
        let (model, frame, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        func titles(_ tab: AdjustInspectorTab?) -> [String] { InspectorMenus.resetMenu(of: tab, frame: frame, model: model).titles }
        #expect(titles(.light) == ["Reset Light", "—", "Reset to Current Auto"])
        #expect(titles(.color) == ["Reset Balance", "Reset Color", "—", "Reset to Current Auto"])
        #expect(titles(.detail) == ["Reset Detail", "—", "Reset to Current Auto"])
        #expect(titles(nil) == ["Reset to Current Auto"])
        #expect(titles(.curve) == ["Reset Curves", "—", "Reset to Current Auto"])
        #expect(titles(.masks) == ["Reset Masks", "—", "Reset to Current Auto"])
        #expect(titles(.lens) == ["Reset Lens", "—", "Reset to Current Auto"])
        #expect(titles(.remove) == ["Reset Removals", "—", "Reset to Current Auto"])
        #expect(titles(.crop) == ["Reset Crop & Transform", "—", "Reset to Current Auto"])
        // With nothing of the frame's own, nothing to reset.
        #expect(InspectorMenus.resetMenu(of: .light, frame: frame, model: model).filter { !$0.isDivider }.allSatisfy { !$0.isEnabled })
        // From an Original the last row returns there, by the Frame menu's name for it.
        model.manualEdits[frame.url] = try edit(on: frame, origin: .original)
        for tab in AdjustInspectorTab.allCases {
            #expect(titles(tab).last == "Reset to Original", "\(tab)")
            #expect(InspectorMenus.resetMenu(of: tab, frame: frame, model: model).last?.id == "frame.reset.original")
        }
    }

    /// The foot's From is a menu: what it is short for, the two starting points, the frame's own checked, then what the
    /// other costs.
    @Test func theStartingPointMenuChecksTheFramesOwnAndSaysWhatTheOtherClears() async throws {
        let (model, frame, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        var menu = InspectorMenus.startingPoint(frame, model: model)
        #expect(menu.titles == ["Starting from", "—", "Auto", "Original", "—", InspectorMenus.startingPointNote])
        #expect(menu.entry("adjust.start.title")?.isEnabled == false)
        #expect(menu.entry("adjust.start.auto")?.isOn == true && menu.entry("adjust.start.original")?.isOn == false)
        #expect(menu.entry("adjust.start.note")?.isEnabled == false)
        // The note names no focus: the choice clears every one's.
        #expect(InspectorMenus.startingPointNote == "Changing it clears all of this frame's adjustments")
        model.manualEdits[frame.url] = try edit(on: frame, origin: .original)
        menu = InspectorMenus.startingPoint(frame, model: model)
        #expect(menu.entry("adjust.start.auto")?.isOn == false && menu.entry("adjust.start.original")?.isOn == true)
        // The choice not made waits for the frame, as the sliders do; the one made is never dimmed.
        #expect(menu.entry("adjust.start.original")?.isEnabled == true)
        #expect(menu.entry("adjust.start.auto")?.isEnabled == model.canChangeStartingPoint(frame))
        // And it is all of them: Color's, Detail's and Crop's go with Light's.
        model.manualEdits[frame.url]?.adjustments = try ManualAdjustments(exposureEV: 0.2)
            .settingPresence(Presence([.saturation: 12, .clarity: 8])).setting(.balance(.warmth), to: 5)
            .settingGeometry(GeometrySettings(straighten: 3))
        #expect([AdjustInspectorTab.light, .color, .detail, .crop].allSatisfy { model.inspectorEdits(for: frame).count(in: $0) > 0 })
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.manualUndoManager = undo
        undo.beginUndoGrouping()
        model.startFrom(.auto, for: frame)
        undo.endUndoGrouping()
        #expect(model.startingPoint(for: frame) == .auto && model.inspectorEdits(for: frame).count == 0)
    }

    /// The foot's three, From, Compare and Reset's glyph, fit beside the spine at either starting point: "From Original" is
    /// the longer. Compare says what it compares to only to VoiceOver and in its help, the menu beside it showing it.
    @Test func theFootFitsThePanelAtEitherStartingPoint() async throws {
        let (model, frame, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = NSApplication.shared
        // At its ideal width the foot is its three and the padding, with no room between them: what the column must hold.
        func width() -> CGFloat {
            let view = NSHostingView(rootView: AdjustFooter(frame: frame).environment(model).fixedSize())
            view.layoutSubtreeIfNeeded()
            return view.fittingSize.width
        }
        let room = Graphite.Metric.adjustPanelWidth - Graphite.Metric.adjustSpine
        #expect(room == Graphite.Metric.adjustColumn + 2 * Graphite.Metric.adjustPadding)
        model.manualEdits[frame.url] = try edit(on: frame)
        #expect(AdjustActionText.compare(from: model.startingPoint(for: frame)) == "Compare to Auto")
        let fromAuto = width()
        #expect(fromAuto <= room, "from Auto the foot takes \(fromAuto)")
        model.manualEdits[frame.url] = try edit(on: frame, origin: .original)
        #expect(AdjustActionText.compare(from: model.startingPoint(for: frame)) == "Compare to Original")
        #expect(width() <= room, "from the Original the foot takes \(width())")
        #expect(width() > fromAuto && fromAuto > 150, "the foot was measured")
    }

    /// A frame that can be adjusted, with Exposure and Clarity moved so that a reset of Light leaves it its edit, and an undo
    /// manager that groups by hand.
    private func ready(_ model: RollModel, _ frame: Frame) throws -> UndoManager {
        let verified = try SourceDigests.shared.digest(of: frame.url)
        model.manualReadySources[frame.url] = verified
        model.record(FrameMeasurement(analysis: ExposureAnalysis(meanStops: 0.3, validWeight: 1), source: verified.source), for: frame)
        model.manualEdits[frame.url] = try edit(on: frame)
        model.manualEdits[frame.url]?.adjustments = try ManualAdjustments(exposureEV: 0.3).settingPresence(try Presence([.clarity: 10]))
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.manualUndoManager = undo
        return undo
    }

    /// A drag on one of the histogram's ranges is a Light row's gesture by another hand: opened at the press, its steps to the
    /// print alone, the edit and one undo step at its end.
    @Test func aDragOnTheHistogramIsOneLightGestureAndOneUndoStep() async throws {
        let (model, frame, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let undo = try ready(model, frame)
        #expect(model.canAdjust(frame))

        undo.beginUndoGrouping()
        var drag = HistogramRangeDrag(at: 0.2, on: frame, model: model)
        #expect(drag.control == .shadows && drag.value == 0)
        drag.move(to: 0.1, on: frame, model: model)
        #expect(drag.value == 10)
        // The print has the step, and the edit not yet.
        #expect(model.printedEdit(for: frame)?.adjustments.value(for: .shadows) == 10)
        #expect(model.manualAdjustments(for: frame).value(for: .shadows) == 0)
        drag.move(to: 0.24, on: frame, model: model)
        // A move that changes nothing sends nothing.
        let printed = model.printedLight
        drag.move(to: 0.24, on: frame, model: model)
        #expect(drag.value == 24 && model.printedLight == printed)
        drag.end(on: frame, model: model)
        undo.endUndoGrouping()
        #expect(model.manualAdjustments(for: frame).value(for: .shadows) == 24 && model.printedLight == nil)
        #expect(undo.undoActionName == "Adjust Frame")
        let menuUndo = try #require(InspectorMenus.resetMenu(of: .light, frame: frame, model: model).entry("edit.undo"))
        #expect(menuUndo.title == undo.undoMenuItemTitle && menuUndo.isEnabled)
        menuUndo.choose()
        #expect(model.manualAdjustments(for: frame).value(for: .shadows) == 0)
        #expect(model.manualAdjustments(for: frame).exposureEV == 0.3, "the rest of the edit is as it was")

        // A press and a release with no move between is a gesture that changes nothing.
        undo.beginUndoGrouping()
        HistogramRangeDrag(at: 0.95, on: frame, model: model).end(on: frame, model: model)
        undo.endUndoGrouping()
        #expect(model.manualAdjustments(for: frame).value(for: .whites) == 0 && model.printedLight == nil)
    }

    @Test func histogramReleaseUsesTheFinalTravelAndHighlightsTheReleaseZone() async throws {
        let (model, frame, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let undo = try ready(model, frame)
        undo.beginUndoGrouping()
        var drag = HistogramRangeDrag(at: 0.20, on: frame, model: model)
        drag.move(to: 0.10, on: frame, model: model)
        drag.release(at: 0.20, hovering: .exposure, on: frame, model: model)
        undo.endUndoGrouping()
        #expect(model.manualAdjustments(for: frame).shadows == 20)
        #expect(model.histogramZone == .exposure && model.printedLight == nil)
        undo.undo()
        #expect(model.manualAdjustments(for: frame).shadows == 0)
    }

    @Test func closingAdjustCommitsTheHeldHistogramValueAsOneUndoStep() async throws {
        let (model, frame, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let undo = try ready(model, frame)
        let shown = model.isAdjustmentsShown
        defer { model.isAdjustmentsShown = shown }
        model.isAdjustmentsShown = true
        undo.beginUndoGrouping()
        var drag = HistogramRangeDrag(at: 0.2, on: frame, model: model)
        drag.move(to: 0.1, on: frame, model: model)
        model.isAdjustmentsShown = false
        drag.release(at: -1.5, hovering: .blacks, on: frame, model: model)
        undo.endUndoGrouping()
        #expect(model.manualAdjustments(for: frame).shadows == 10)
        #expect(model.printedLight == nil && model.lightAdjusting == nil)
        undo.undo()
        #expect(model.manualAdjustments(for: frame).shadows == 0)
    }

    @Test func openingSettingsCommitsTheHistogramBeforeThePanelMoves() async throws {
        let (model, frame, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let undo = try ready(model, frame)
        let shown = model.isAdjustmentsShown
        defer { model.isAdjustmentsShown = shown }
        model.openFrame()
        model.isAdjustmentsShown = true
        undo.beginUndoGrouping()
        var drag = HistogramRangeDrag(at: 0.2, on: frame, model: model)
        drag.move(to: 0.1, on: frame, model: model)
        model.showWorkspacePage(.settings)
        #expect(model.adjustInspectorFrame == nil)
        #expect(model.manualAdjustments(for: frame).shadows == 10 && model.printedLight == nil)
        model.showWorkspacePage(.roll)
        drag.release(at: -1.5, hovering: .blacks, on: frame, model: model)
        undo.endUndoGrouping()
        #expect(model.histogramZone == nil && model.manualAdjustments(for: frame).shadows == 10)
        undo.undo()
        #expect(model.manualAdjustments(for: frame).shadows == 0 && !undo.canUndo)
        undo.redo()
        #expect(model.manualAdjustments(for: frame).shadows == 10)
    }

    @Test(arguments: [false, true])
    func undoUnderAHistogramDragKeepsAllSubsequentTravel(intermediateEvent: Bool) async throws {
        let (model, frame, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let undo = try ready(model, frame)
        undo.beginUndoGrouping()
        model.moveLight(.light(.contrast), to: 5, for: frame)
        undo.endUndoGrouping()
        var drag = HistogramRangeDrag(at: 0.2, on: frame, model: model)
        drag.move(to: 0.1, on: frame, model: model)
        undo.undo()
        undo.beginUndoGrouping()
        if intermediateEvent { drag.move(to: 0.112, on: frame, model: model) }
        drag.release(at: 0.2, hovering: .exposure, on: frame, model: model)
        undo.endUndoGrouping()
        #expect(model.manualAdjustments(for: frame).contrast == 0)
        #expect(model.manualAdjustments(for: frame).shadows == 10)
        undo.undo()
        #expect(model.manualAdjustments(for: frame).shadows == 0)
    }

    /// A reset under a drag on the histogram replaces the drag's gesture, as it does a row's: the drag goes on from the value
    /// the reset left and from where the pointer then is, and what it sets after is written at its end.
    @Test func aResetUnderADragOnTheHistogramIsWhereTheDragGoesOnFrom() async throws {
        let (model, frame, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let undo = try ready(model, frame)

        undo.beginUndoGrouping()
        var drag = HistogramRangeDrag(at: 0.5, on: frame, model: model)
        #expect(drag.control == .exposure && drag.value == 0.3)
        drag.move(to: 0.2, on: frame, model: model)
        #expect(drag.value == 1.3)
        let generation = model.lightGestureGeneration
        model.resetLight(for: frame)
        #expect(model.lightGestureGeneration == generation + 1)
        #expect(model.manualAdjustments(for: frame).exposureEV == 0)
        // The first movement after the reset counts from the last event before it.
        drag.move(to: 0.3, on: frame, model: model)
        #expect(drag.value == 0.5)
        drag.move(to: 0.4, on: frame, model: model)
        #expect(drag.value == 1)
        drag.end(on: frame, model: model)
        undo.endUndoGrouping()
        #expect(model.manualAdjustments(for: frame).exposureEV == 1 && model.printedLight == nil)
    }

    /// A double-click on a range of the histogram resets its control: one step, and nothing at zero.
    @Test func aDoubleClickOnTheHistogramResetsItsRangesControl() async throws {
        let (model, frame, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let undo = try ready(model, frame)
        undo.beginUndoGrouping()
        HistogramRangeDrag.reset(.exposure, on: frame, model: model)
        undo.endUndoGrouping()
        #expect(model.manualAdjustments(for: frame).exposureEV == 0 && undo.undoActionName == "Adjust Frame")
        // At zero there is nothing to reset: no gesture, so no group is needed for it.
        HistogramRangeDrag.reset(.exposure, on: frame, model: model)
        HistogramRangeDrag.reset(.blacks, on: frame, model: model)
        #expect(model.manualAdjustments(for: frame).exposureEV == 0 && model.printedLight == nil)
        undo.undo()
        #expect(model.manualAdjustments(for: frame).exposureEV == 0.3)
    }

    /// A press on Add while its popover is up closes the popover as the press goes down, and Add's own action, which follows
    /// as it comes up, does not open it again.
    @Test func addDoesNotOpenThePopoverItsOwnPressHasJustClosed() {
        let closed = Date(timeIntervalSinceReferenceDate: 1000)
        #expect(MasksInspector.addToggles(dismissed: nil, now: closed))
        #expect(!MasksInspector.addToggles(dismissed: closed, now: closed.addingTimeInterval(0.08)))
        #expect(!MasksInspector.addToggles(dismissed: closed, now: closed.addingTimeInterval(MasksInspector.dismissalWindow)))
        #expect(MasksInspector.addToggles(dismissed: closed, now: closed.addingTimeInterval(MasksInspector.dismissalWindow + 0.01)))
    }

    @Test func aSectionCountsChangesOfItsOwn() async throws {
        let (model, frame, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(AdjustInspectorTab.allCases.allSatisfy { model.inspectorEdits(for: frame).count(in: $0) == 0 })
        model.manualEdits[frame.url] = try edit(on: frame)
        #expect(AdjustInspectorTab.allCases.filter { model.inspectorEdits(for: frame).count(in: $0) > 0 } == [.light])
        // Presence's five are on two pages: its two of the print's colour on Color, its three of the scene's detail on Detail.
        var values = try ManualAdjustments().settingPresence(try Presence([.clarity: 10]))
        model.manualEdits[frame.url]?.adjustments = values
        #expect(AdjustInspectorTab.allCases.filter { model.inspectorEdits(for: frame).count(in: $0) > 0 } == [.detail])
        values = try ManualAdjustments().settingPresence(try Presence([.vibrance: 10])).setting(.balance(.warmth), to: 4)
        model.manualEdits[frame.url]?.adjustments = values
        #expect(AdjustInspectorTab.allCases.filter { model.inspectorEdits(for: frame).count(in: $0) > 0 } == [.color])
        #expect(model.inspectorEdits(for: frame).count(in: .color) == 2)
        values = try ManualAdjustments().settingCurves(try ToneCurves.identity.setting(.tone, to: ToneCurves.Preset.softContrast.curve))
        model.manualEdits[frame.url]?.adjustments = values
        #expect(AdjustInspectorTab.allCases.filter { model.inspectorEdits(for: frame).count(in: $0) > 0 } == [.curve])
        values = try ManualAdjustments().settingMasks(try MaskSet(masks: [Self.mask()]))
        model.manualEdits[frame.url]?.adjustments = values
        #expect(AdjustInspectorTab.allCases.filter { model.inspectorEdits(for: frame).count(in: $0) > 0 } == [.masks])
        model.manualEdits[frame.url]?.adjustments = ManualAdjustments.identity.settingGeometry(try GeometrySettings(straighten: 5))
        #expect(AdjustInspectorTab.allCases.filter { model.inspectorEdits(for: frame).count(in: $0) > 0 } == [.crop])
    }

    /// One page is open at a time. Edits is over the focus that was open: no focus is open under it, so its tool is put down,
    /// and the spine or a menu command comes back to a focus.
    @Test func editsPutsDownTheToolAndACommandOpensItsFocus() async throws {
        let (model, frame, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let preferred = model.adjustTab, shown = model.isAdjustmentsShown
        defer { model.adjustTab = preferred; model.isAdjustmentsShown = shown }

        model.openFrame()
        model.showInspector(tab: .masks)
        let mask = Self.mask()
        model.maskEditor.selection = .init(mask: mask.id, component: nil)
        #expect(model.openAdjustSection == .masks && model.inspectorNavigation.page == .focus(.masks))
        model.openInspectorEdits(for: frame)
        #expect(model.openAdjustSection == nil && model.inspectorNavigation.page == .edits)
        #expect(model.maskEditor.selection == nil)
        // The focus it is over is kept, for the launch after this one and for the way back.
        #expect(model.adjustTab == .masks)
        #expect(InspectorMenus.resetMenu(of: model.openAdjustSection, frame: frame, model: model).titles == ["Reset to Current Auto"])

        model.openInspectorSection(.masks, for: frame)
        #expect(model.openAdjustSection == .masks)
        model.showInspectorEdits()
        #expect(model.inspectorNavigation.page == .edits && model.isAdjustmentsShown)
        model.showInspector(tab: .curve)
        #expect(model.openAdjustSection == .curve)
        #expect(model.curveGraphFocusRequest?.frame == frame.url)
        model.openInspectorSection(.lens, for: frame)
        #expect(model.openAdjustSection == .lens && model.curveGraphFocusRequest == nil)
    }

    /// A page comes in from the side of the spine its item is on, Edits from below; and leaving a focus by its own key goes
    /// back to the one that was open before it.
    @Test func navigationKnowsWhichWayItWentAndWhereItCameFrom() {
        var navigation = AdjustInspectorNavigation()
        #expect(navigation.page == .focus(.light) && navigation.travel == 1 && navigation.previousSection == nil)
        navigation.open(.masks)
        #expect(navigation.travel == 1 && navigation.previousSection == .light)
        navigation.open(.color)
        #expect(navigation.travel == -1 && navigation.previousSection == .masks)
        navigation.showEdits()
        #expect(navigation.travel == 1 && navigation.openSection == nil && navigation.preferredSection == .color)
        // Back to the focus Edits was over: up the spine, and nothing came before it that it did not already have.
        navigation.open(.color)
        #expect(navigation.travel == -1 && navigation.page == .focus(.color) && navigation.previousSection == .masks)
        navigation.open(.crop)
        navigation.leave(.crop)
        #expect(navigation.page == .focus(.color))
        // Leaving a focus that is not open is nothing; with nothing before it, Crop gives way to Light.
        navigation.leave(.crop)
        #expect(navigation.page == .focus(.color))
        var fresh = AdjustInspectorNavigation(preferredSection: .crop)
        fresh.leave(.crop)
        #expect(fresh.page == .focus(.light))
        // A jump opens the page of what it was for and names it; any other move forgets it.
        navigation.reveal(.slider(.presence(.clarity)))
        #expect(navigation.page == .focus(.detail) && navigation.destination == .slider(.presence(.clarity)))
        navigation.open(.detail)
        #expect(navigation.destination == nil)
        #expect(AdjustInspectorPage.edits.order == AdjustInspectorTab.allCases.count)
    }

    @Test func aDeferredCurveFocusRequestBelongsToItsOriginalFrame() async throws {
        let (model, first, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let preferred = model.adjustTab, shown = model.isAdjustmentsShown
        defer { model.adjustTab = preferred; model.isAdjustmentsShown = shown }
        let second = try #require(model.roll?.frames.first { $0.id != first.id })
        _ = try ready(model, first)
        _ = try ready(model, second)
        model.openFrame()
        model.manualErrors[first.url] = "The saved adjustment uses an older rendering version."
        model.revealInspectorEdit(.curve(.green))
        let delayed = try #require(model.pendingCurveGraphFocus(for: first))
        #expect(!delayed())
        model.selection = second.id
        #expect(model.pendingCurveGraphFocus(for: second) == nil)
        model.selection = first.id
        model.manualErrors[first.url] = nil
        model.showInspector(tab: .curve)
        let current = try #require(model.pendingCurveGraphFocus(for: first))
        #expect(!delayed())
        #expect(current())
        #expect(!current())
    }

    @Test func editedDestinationsReachTheirToolAndStackedNoticesLeaveRoomToScroll() async throws {
        let (model, frame, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let preferred = model.adjustTab, shown = model.isAdjustmentsShown
        defer { model.adjustTab = preferred; model.isAdjustmentsShown = shown }
        _ = try ready(model, frame)
        model.openFrame()
        model.showInspector(tab: .light)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Graphite.Metric.adjustPanelWidth, height: 502),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: ManualAdjustmentsView(frame: frame).environment(model))
        host.sizingOptions = []
        window.contentView = host
        func first<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
            if let match = view as? T { return match }
            return view.subviews.lazy.compactMap { first(type, in: $0) }.first
        }
        func settle() async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            host.layoutSubtreeIfNeeded()
        }

        try await settle()
        model.openInspectorEdits(for: frame)
        try await settle()
        model.revealInspectorEdit(.curve(.green))
        try await settle()
        let graph = try #require(first(CurveGraphView.self, in: host))
        #expect(graph.channel == .green)
        graph.onChannel?(.blue)
        try await settle()
        model.showInspector(tab: .curve)
        try await settle()
        #expect(graph.channel == .blue)
        model.revealInspectorEdit(.curve(.tone))
        try await settle()
        #expect(graph.channel == .tone)
        model.openInspectorEdits(for: frame)
        let id = UUID()
        model.revealInspectorEdit(.removal(id))
        #expect(model.openAdjustSection == .remove && model.inspectorNavigation.destination == .removal(id))
        model.showInspector(tab: .masks)
        #expect(model.inspectorNavigation.destination == nil)

        let raster = try MaskRaster(width: 16, height: 16, plane: Array(repeating: 255, count: 256)).ref
        let picture = try MaskFrame(orientation: 1, width: 7008, height: 4672, decoder: .raw9, lensCorrection: true)
        let selection = SmartSelection(kind: .background, raster: raster, frame: picture)
        let mask = Mask(components: [MaskComponent(shape: .smart(selection))])
        model.manualEdits[frame.url]?.adjustments = try ManualAdjustments.identity.settingMasks(MaskSet(masks: [mask]))
        model.maskSeedDamage[frame.url] = [raster.id]
        model.maskSeedUnsaved.insert(frame.url)
        model.isBalanced = true
        try await settle()
        let scroll = try #require(first(NSScrollView.self, in: host))
        let document = try #require(scroll.documentView)
        #expect(scroll.contentSize.height > 100)
        document.scrollToVisible(NSRect(x: 0, y: document.bounds.maxY - 8, width: 8, height: 8))
        #expect(scroll.documentVisibleRect.maxY >= document.bounds.maxY - 1)
    }

    @Test func editedCountIncludesEachChangedControlAndSavedObjectOnce() throws {
        let id = try #require(PatchID(hex: String(repeating: "a", count: 64)))
        let patch = try PatchRef(id: id, width: 16, height: 16)
        let removal = Removal(patch: patch, isOn: false)
        let mask = Self.mask(isEnabled: false)
        let lens = try LensSettings.default.setting(.purpleHueLow, to: 20)
            .settingDistortion(isOn: false)
        let curves = try ToneCurves.identity.setting(.green, to: ToneCurves.Preset.liftedBlacks.curve)
        let values = try ManualAdjustments(exposureEV: 0.35, shadows: 24)
            .settingPresence(Presence([.clarity: 10, .saturation: -6])).settingCurves(curves)
            .settingMasks(MaskSet(masks: [mask])).settingLens(lens).settingRemovals([removal])
        let edits = InspectorEdits(values)
        // The whole picture's sliders in the order of their pages and rows, each on the page that has its row.
        #expect(edits.sliders == [.light(.exposure), .light(.shadows), .presence(.saturation), .presence(.clarity)])
        #expect(edits.sliders(in: .light) == [.light(.exposure), .light(.shadows)])
        #expect(edits.sliders(in: .color) == [.presence(.saturation)] && edits.sliders(in: .detail) == [.presence(.clarity)])
        #expect(edits.curves == [.green])
        #expect(edits.lens == [.purpleHueLow] && edits.distortionChanged)
        #expect(edits.masks == [mask] && edits.removals == [removal])
        #expect(edits.count == 9)
        #expect(edits.summary(for: .light) == "2 edits" && edits.summary(for: .color) == "1 edit")
        #expect(edits.summary(for: .curve) == "Green shaped")
        #expect(edits.summary(for: .masks) == "1 mask")
        #expect(edits.summary(for: .remove) == "1 removal")
        #expect(edits.summary(for: .crop) == "Original")
        #expect(InspectorEdits(.identity).count == 0)
        #expect(AdjustInspectorTab.allCases.allSatisfy { tab in InspectorEdits(.identity).lines(in: tab).isEmpty })
    }

    /// Edits' lines: each thing the frame holds by its name and where it stands, in the order of its page, and where a click
    /// on it goes.
    @Test func editsListsEachEditByItsNameAndWhereItStands() throws {
        let mask = Self.mask(values: try ManualAdjustments(exposureEV: -0.6)), off = Self.mask(isEnabled: false)
        let lens = try LensSettings.default.setting(.purpleHueHigh, to: 60).setting(.greenAmount, to: 7).settingDistortion(isOn: false)
        let curves = try ToneCurves.identity.setting(.tone, to: ToneCurves.Preset.softContrast.curve)
        let geometry = try GeometrySettings(straighten: 1.5).settingOrientation(GeometrySettings.Orientation(quarterTurns: 1, flipHorizontal: true))
        let values = try ManualAdjustments(exposureEV: 0.35, shadows: -24)
            .settingPresence(Presence([.dehaze: 12, .vibrance: 8])).setting(.balance(.warmth), to: 4).settingCurves(curves)
            .settingMasks(MaskSet(masks: [mask, off])).settingLens(lens).settingGeometry(geometry)
        let edits = InspectorEdits(values)
        func lines(_ tab: AdjustInspectorTab) -> [String] { edits.lines(in: tab, maskNames: [mask.id: "Sky"]).map { "\($0.title): \($0.value)" } }
        func value(_ slider: ManualAdjustments.Slider, _ value: Float) -> String {
            AdjustmentSliderSpec.light(slider).formatted(value) + AdjustmentSliderSpec.light(slider).unit
        }
        #expect(lines(.light) == ["Exposure: \(value(.light(.exposure), 0.35))", "Shadows: \(value(.light(.shadows), -24))"])
        #expect(lines(.color) == ["Warmth: \(value(.balance(.warmth), 4))", "Vibrance: \(value(.presence(.vibrance), 8))"])
        #expect(lines(.detail) == ["Dehaze: \(value(.presence(.dehaze), 12))"])
        #expect(lines(.curve) == ["Tone curve: \(ToneCurves.Preset.softContrast.title)"])
        // A mask by the name the model gives it, saying what it does as its row does, or that it is off.
        #expect(lines(.masks) == ["Sky: \(MaskSummary.line(for: mask))", "Mask: Off"])
        // Lens: the switch, the amounts, then a Defringe range as one line for its two ends.
        #expect(lines(.lens) == ["Distortion: Off", "Green Amount: 7", "Purple Hue: \(Int(LensSettings.Control.purpleHueLow.defaultValue)) to 60"])
        #expect(lines(.crop).first == "Orientation: 90° CW · Flipped" && lines(.crop).last?.hasPrefix("Straighten: ") == true)
        #expect(lines(.remove).isEmpty)
        #expect(edits.count == AdjustInspectorTab.allCases.reduce(0) { sum, tab in sum + edits.lines(in: tab).count })

        // Where a click goes: the row itself where it is a slider's, and the face of Crop that has it.
        let items = AdjustInspectorTab.allCases.flatMap { tab -> [InspectorEdits.Line] in edits.lines(in: tab) }.map(\.item)
        #expect(Set(items).count == items.count)
        #expect(items.allSatisfy { item in AdjustInspectorTab.allCases.contains { edits.lines(in: $0).contains { $0.item == item } && InspectorDestination(item).section == $0 } })
        // Crop's lines that are no slider each lead to their own control, on the face that has it.
        #expect(InspectorDestination(.crop) == .crop && InspectorDestination(.constrainToImage) == .constrainToImage)
        #expect(InspectorDestination(.orientation) == .orientation && InspectorDestination(.warp) == .warp)
        #expect([InspectorDestination.crop, .constrainToImage, .orientation].allSatisfy { $0.section == .crop && $0.cropFace == .crop })
        #expect(InspectorDestination(.warp).section == .crop && InspectorDestination(.warp).cropFace == .perspective)
        // Distortion's line is its switch's, not the Amount the switch stills.
        #expect(InspectorDestination(.distortion) == .distortion && InspectorDestination.distortion.section == .lens)
        #expect(InspectorDestination.distortion.cropFace == nil)
        #expect(InspectorDestination.slider(.geometry(.straighten)).cropFace == .crop)
        #expect(InspectorDestination.slider(.geometry(.vertical)).cropFace == .perspective)
        #expect(InspectorDestination.slider(.light(.exposure)).cropFace == nil)
        #expect(InspectorDestination(.hueRange(low: .purpleHueLow, high: .purpleHueHigh)) == .slider(.lens(.purpleHueLow)))
        #expect(InspectorEdits.curveDetail(.identity) == ToneCurves.Preset.linear.title)
        #expect(AdjustEditsView.empty(from: .auto).contains("Auto") && AdjustEditsView.empty(from: .original).contains("Original"))

        // Everything of Crop's the frame keeps is a line, in the order of Crop's faces: Constrain to Image off is one of its
        // own, and an aspect lock with the whole picture the Crop line, as each is something the frame holds.
        func cropLines(_ geometry: GeometrySettings) -> [String] {
            InspectorEdits(ManualAdjustments.identity.settingGeometry(geometry)).lines(in: .crop).map { "\($0.title): \($0.value)" }
        }
        #expect(cropLines(try GeometrySettings(constrainToImage: false)) == ["Constrain to Image: Off"])
        #expect(InspectorEdits(ManualAdjustments.identity.settingGeometry(try GeometrySettings(constrainToImage: false))).summary(for: .crop) == "1 edit")
        #expect(cropLines(try GeometrySettings(aspectLock: .free)) == ["Crop: Free aspect"])
        let square = try GeometrySettings(crop: .init(x: 1 / 6, width: 2 / 3), aspectLock: .custom(width: 1, height: 1))
        let kept = (square.crop.width * square.crop.height).formatted(.percent.precision(.fractionLength(0)))
        #expect(cropLines(square) == ["Crop: \(kept) kept · 1:1"])
        let all = try GeometrySettings(crop: square.crop, aspectLock: .free, orientation: GeometrySettings.Orientation(quarterTurns: 2),
                                       straighten: 2, perspective: GeometrySettings.Perspective(vertical: 10), constrainToImage: false)
        #expect(cropLines(all).map { String($0.prefix { $0 != ":" }) } == ["Crop", "Constrain to Image", "Orientation", "Straighten", "Vertical"])
    }

    /// A line's clearing takes that one edit back, as its own control's reset does, and leaves the rest: one undo step each.
    @Test func clearingALineOfEditsClearsThatEditAlone() async throws {
        let (model, frame, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let undo = try ready(model, frame)
        let mask = Self.mask()
        let lens = try LensSettings.default.setting(.purpleHueLow, to: 20).setting(.greenAmount, to: 7)
        let curves = try ToneCurves.identity.setting(.green, to: ToneCurves.Preset.liftedBlacks.curve)
        model.manualEdits[frame.url]?.adjustments = try ManualAdjustments(exposureEV: 0.35, shadows: 24)
            .settingPresence(Presence([.clarity: 10])).settingCurves(curves).settingMasks(MaskSet(masks: [mask])).settingLens(lens)
            .settingGeometry(GeometrySettings(straighten: 2))
        func count() -> Int { model.inspectorEdits(for: frame).count }
        func clear(_ item: InspectorEdits.Line.Item) {
            undo.beginUndoGrouping()
            model.clearInspectorEdit(item, for: frame)
            undo.endUndoGrouping()
        }
        #expect(count() == 8)
        clear(.slider(.presence(.clarity)))
        #expect(model.manualAdjustments(for: frame).presence.clarity == 0 && count() == 7)
        #expect(model.manualAdjustments(for: frame).exposureEV == 0.35)
        undo.undo()
        #expect(model.manualAdjustments(for: frame).presence.clarity == 10 && count() == 8)
        clear(.slider(.presence(.clarity)))
        clear(.curve(.green))
        #expect(model.manualAdjustments(for: frame).curves.isIdentity && count() == 6)
        clear(.hueRange(low: .purpleHueLow, high: .purpleHueHigh))
        #expect(model.lensSettings(for: frame).value(for: .purpleHueLow) == LensSettings.Control.purpleHueLow.defaultValue && count() == 5)
        #expect(model.lensSettings(for: frame).defringe.greenAmount == 7)
        clear(.slider(.lens(.greenAmount)))
        #expect(model.lensSettings(for: frame) == .default && count() == 4)
        clear(.slider(.geometry(.straighten)))
        #expect(model.geometrySettings(for: frame).straighten == 0 && count() == 3)
        clear(.mask(mask.id))
        #expect(model.masks(for: frame).isEmpty && count() == 2)
        #expect(model.inspectorEdits(for: frame).sliders == [.light(.exposure), .light(.shadows)])
    }

    /// Clearing Crop on a turned frame gives back the crop the turn leaves while Constrain to Image keeps the crop inside the
    /// picture, so no corner is left uncovered, the turn and the constraint kept; with the constraint off, the whole canvas. A
    /// crop that is only the turn's is no line of Edits.
    @Test func clearingCropOnATurnedFrameKeepsItInsideThePicture() async throws {
        let (model, frame, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let undo = try ready(model, frame)
        let (width, height) = FrameAspect.sourceDimensions(for: frame)
        func covered(_ geometry: GeometrySettings) throws -> Bool {
            try ResolvedGeometry(geometry, sourceWidth: width, sourceHeight: height, applyCrop: false).containsCrop(geometry.crop)
        }
        func step(_ change: () -> Void) {
            undo.beginUndoGrouping()
            change()
            undo.endUndoGrouping()
        }
        func items() -> [InspectorEdits.Line.Item] {
            model.inspectorEditLines(in: .crop, of: model.inspectorEdits(for: frame), for: frame).map(\.item)
        }
        // Straightened 15° by its slider: the crop the turn leaves is the turn's own, and Edits has Straighten alone.
        step {
            model.beginCropAdjusting(for: frame)
            model.moveGeometrySlider(.straighten, to: 15, for: frame)
            model.endCropAdjusting(for: frame)
        }
        let turned = model.geometrySettings(for: frame)
        #expect(turned.straighten == 15 && turned.constrainToImage && !turned.crop.isFull)
        #expect(try covered(turned))
        #expect(items() == [.slider(.geometry(.straighten))])

        // A crop of the person's inside it is a line, and clearing it gives the turn's crop back, not the whole canvas.
        let cut = try GeometrySettings.CropRect(x: 0.3, y: 0.3, width: 0.3, height: 0.3)
        step { model.setGeometry((try? turned.settingCrop(cut).settingAspectLock(.free)) ?? turned, for: frame) }
        #expect(items() == [.crop, .slider(.geometry(.straighten))])
        step { model.clearInspectorEdit(.crop, for: frame) }
        let cleared = model.geometrySettings(for: frame)
        #expect(cleared.straighten == 15 && cleared.constrainToImage && cleared.aspectLock == .original)
        #expect(CropInteraction.isFit(cleared.crop, turned.crop))
        #expect(try covered(cleared))
        #expect(items() == [.slider(.geometry(.straighten))])

        // Constrain to Image off is a line of its own; a crop cleared under it is the whole canvas, corners and all.
        step { model.setConstrainToImage(false, for: frame) }
        step { model.setGeometry(model.geometrySettings(for: frame).settingCrop(cut), for: frame) }
        #expect(items() == [.crop, .constrainToImage, .slider(.geometry(.straighten))])
        step { model.clearInspectorEdit(.crop, for: frame) }
        #expect(model.geometrySettings(for: frame).crop.isFull && model.geometrySettings(for: frame).straighten == 15)
        #expect(try !covered(model.geometrySettings(for: frame)))
        // Clearing that line turns the constraint back on, as its switch does, and the crop comes back inside the picture.
        step { model.clearInspectorEdit(.constrainToImage, for: frame) }
        let constrained = model.geometrySettings(for: frame)
        #expect(constrained.constrainToImage && CropInteraction.isFit(constrained.crop, turned.crop))
        #expect(try covered(constrained))
        #expect(items() == [.slider(.geometry(.straighten))])
        undo.undo()
        #expect(!model.geometrySettings(for: frame).constrainToImage)
    }

    /// Auto is asked about the picture on screen at its press, the frame's file as it was then. A raw put in its place
    /// before Auto runs is another photograph: nothing is done to it, and nothing said.
    @Test func autoStraightenIsOnlyForThePictureItWasAskedAbout() async throws {
        let (model, frame, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try ready(model, frame)
        let asked = model.pictureSource(for: frame)
        try #require(asked.isCurrent)
        var replaced = asked
        replaced.source = nil
        await model.autoStraighten(for: frame, source: replaced)
        #expect(model.cropEditor.validationMessage == nil && model.geometrySettings(for: frame) == .identity)
        // The same press on the picture that is there gets as far as looking for it on the canvas, which this test has none of.
        await model.autoStraighten(for: frame, source: asked)
        #expect(model.cropEditor.validationMessage == "The photo is still loading. Try Auto again in a moment.")
    }

    /// A typed size counts the pixels of the raw they were read from. Once another file stands at its path the count is of
    /// a picture that is gone, and nothing is resized, even before the roll has heard of the change.
    @Test func aTypedSizeIsOnlyForTheRawItsPixelsWereReadFrom() async throws {
        let (model, frame, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let undo = try ready(model, frame)
        func resize(to width: Int) {
            undo.beginUndoGrouping()
            model.resizeCrop(.width, to: width, for: frame)
            undo.endUndoGrouping()
        }
        let request = model.pictureSource(for: frame), native = CropSizing.Size(width: 6000, height: 4000)
        try #require(request.isCurrent)
        model.frameNativeSize = FrameNativeSize(request: request, size: native)
        resize(to: 3000)
        #expect(model.cropEditor.validationMessage == nil)
        let resized = model.geometrySettings(for: frame)
        #expect(CropSizing(source: native, settings: resized).pixels == .init(width: 3000, height: 2000))
        try (Data(contentsOf: frame.url) + Data([0])).write(to: frame.url, options: .atomic)
        #expect(model.pictureSource(for: frame) == request && !request.isCurrent)
        resize(to: 1500)
        #expect(model.geometrySettings(for: frame) == resized)
        // And it is said, so the field keeps what was typed and Done does not leave as though it had been resized.
        #expect(model.cropEditor.validationMessage == "This photo’s file has changed. Try again once it reloads.")
    }

    /// Straighten fits the intended crop at every step. Perspective edits keep their existing
    /// conservative behavior when an earlier crop cannot be inferred from the visible rectangle.
    @Test func clearingATurnLeavesNoCropBehind() async throws {
        let (model, frame, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let undo = try ready(model, frame)
        let (width, height) = FrameAspect.sourceDimensions(for: frame)
        func step(_ change: () -> Void) {
            undo.beginUndoGrouping()
            change()
            undo.endUndoGrouping()
        }
        func drag(_ control: GeometrySettings.Control, through values: [Float]) {
            step {
                model.beginCropAdjusting(for: frame)
                for value in values { model.moveGeometrySlider(control, to: value, for: frame) }
                model.endCropAdjusting(for: frame)
            }
        }
        func fit(_ degrees: Float) throws -> GeometrySettings.CropRect {
            try GeometrySettings(straighten: degrees).constrainedCrop(sourceWidth: width, sourceHeight: height)
        }
        func fit(scale: Float) throws -> GeometrySettings.CropRect {
            try GeometrySettings(perspective: GeometrySettings.Perspective(scale: scale)).constrainedCrop(sourceWidth: width, sourceHeight: height)
        }
        func geometry() -> GeometrySettings { model.geometrySettings(for: frame) }
        func items() -> [InspectorEdits.Line.Item] {
            model.inspectorEditLines(in: .crop, of: model.inspectorEdits(for: frame), for: frame).map(\.item)
        }

        // Straighten 15°, Edits' one line, then cleared: the whole picture again, and nothing of Crop's left.
        drag(.straighten, through: [15])
        #expect(CropInteraction.isFit(geometry().crop, try fit(15)) && items() == [.slider(.geometry(.straighten))])
        step { model.clearInspectorEdit(.slider(.geometry(.straighten)), for: frame) }
        #expect(geometry().straighten == 0 && geometry().crop.isFull)
        #expect(model.inspectorEdits(for: frame).count(in: .crop) == 0)

        // Passing through 20° must not leave the tighter crop behind when the user settles on 15°.
        drag(.straighten, through: [10, 20, 15])
        #expect(CropInteraction.isFit(geometry().crop, try fit(15)))
        #expect(items() == [.slider(.geometry(.straighten))])
        drag(.straighten, through: [-10, 0])
        #expect(geometry().crop.isFull && items().isEmpty)

        // A deliberate crop can land exactly on the same fit as an untrimmed photo. Keep it listed
        // and restore it when the turn is cleared, including after Undo.
        let requested = try GeometrySettings.CropRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
        step { model.setGeometry(geometry().settingCrop(requested), for: frame) }
        drag(.straighten, through: [25, 20])
        #expect(CropInteraction.isFit(geometry().crop, try fit(20)))
        #expect(items() == [.crop, .slider(.geometry(.straighten))])
        step { model.clearInspectorEdit(.slider(.geometry(.straighten)), for: frame) }
        #expect(geometry().straighten == 0 && geometry().crop == requested && items() == [.crop])
        undo.undo()
        #expect(geometry().straighten == 20 && geometry().straightenReference == requested)
        drag(.straighten, through: [0])
        #expect(geometry().crop == requested)
        step { model.clearInspectorEdit(.crop, for: frame) }
        #expect(geometry().crop.isFull && items().isEmpty)

        // The same holds when a Transform slider is cleared under the turn: the crop on screen lands on the turn's own fit,
        // and what the turn kept says it is the person's, so it stays, listed, and is not swapped for the whole picture.
        step { model.setGeometry(geometry().settingCrop(requested), for: frame) }
        drag(.scale, through: [98])
        drag(.straighten, through: [20])
        let onTheFit = geometry().crop
        #expect(geometry().straightenReference.map { CropInteraction.isFit($0, requested) } == true)
        #expect(CropInteraction.isFit(onTheFit, model.restingCrop(of: geometry(), for: frame)))
        #expect(items() == [.crop, .slider(.geometry(.straighten)), .slider(.geometry(.scale))])
        step { model.clearInspectorEdit(.slider(.geometry(.scale)), for: frame) }
        #expect(geometry().perspective.scale == 100 && geometry().straighten == 20 && geometry().crop == onTheFit)
        #expect(items() == [.crop, .slider(.geometry(.straighten))])
        step { model.setGeometry(.identity, for: frame) }
        #expect(items().isEmpty)

        // A crop of the person's that Scale cuts down to just what the smaller picture leaves is kept as Scale comes back,
        // within one drag and across two: never the whole frame again.
        let cut = try GeometrySettings.CropRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8), scaled = try fit(scale: 70)
        #expect(scaled.width < cut.width && scaled.height < cut.height)
        step { model.setGeometry(geometry().settingCrop(cut), for: frame) }
        drag(.scale, through: [85, 70])
        #expect(CropInteraction.isFit(geometry().crop, scaled) && items() == [.slider(.geometry(.scale))])
        drag(.scale, through: [85, 100])
        #expect(geometry().perspective.scale == 100 && !geometry().crop.isFull)
        #expect(CropInteraction.isFit(geometry().crop, scaled) && items() == [.crop])
        step { model.setGeometry(geometry().settingCrop(cut), for: frame) }
        drag(.scale, through: [85, 70, 85, 100])
        #expect(geometry().perspective.scale == 100 && CropInteraction.isFit(geometry().crop, scaled) && items() == [.crop])
        // Clearing Scale from Edits where Edits showed no crop gives the whole picture: Edits goes by what it shows.
        drag(.scale, through: [70])
        #expect(items() == [.slider(.geometry(.scale))])
        step { model.clearInspectorEdit(.slider(.geometry(.scale)), for: frame) }
        #expect(geometry().perspective.scale == 100 && geometry().crop.isFull && items().isEmpty)

        // Clearing a warp from Edits gives back the crop the warp left, as clearing a turn does; its Clear button keeps it.
        let quad = try GeometrySettings.CornerQuad(topLeft: MaskPoint(x: 0.1, y: 0.05), topRight: MaskPoint(x: 0.9, y: 0),
                                                   bottomRight: MaskPoint(x: 1, y: 1), bottomLeft: MaskPoint(x: 0, y: 1))
        let warped = try GeometrySettings(warpMode: .quad(quad))
        let warpedFit = warped.constrainedCrop(sourceWidth: width, sourceHeight: height)
        #expect(!warpedFit.isFull)
        step { model.setGeometry(warped.settingCrop(warpedFit), for: frame) }
        #expect(items() == [.warp])
        step { model.clearInspectorEdit(.warp, for: frame) }
        #expect(geometry().warpMode == .sliders && geometry().crop.isFull)
        #expect(model.inspectorEdits(for: frame).count(in: .crop) == 0)
        step { model.setGeometry(warped.settingCrop(warpedFit), for: frame) }
        step { model.clearWarp(for: frame) }
        #expect(geometry().warpMode == .sliders && CropInteraction.isFit(geometry().crop, warpedFit))

        // Where the rest is the whole picture it is exact: a trim of a pixel a side is a crop.
        let pixel = 1 / Float(width)
        let trim = try GeometrySettings.CropRect(x: pixel, y: pixel, width: 1 - 2 * pixel, height: 1 - 2 * pixel)
        #expect(InspectorEdits(ManualAdjustments.identity.settingGeometry(try GeometrySettings(crop: trim))).isCropped)

        // On a turned frame the fit the canvas and the agent solve at the camera's own size is still the fit Edits solves at
        // 6000 pixels, at the largest gap the sizes leave (Scale 99) as at a straighten; a pixel trimmed from each side of the
        // fit is a crop, kept as the turn is cleared (Kody on #142). The trim keeps the picture's shape, so it is kept as it is.
        for long in [4240, 7008, 9504] {
            let (w, h) = FrameAspect.sourceDimensions(for: frame, nativeLongSide: long)
            for turn in [try GeometrySettings(straighten: 15), try GeometrySettings(perspective: GeometrySettings.Perspective(scale: 99))] {
                let native = turn.settingCrop(turn.constrainedCrop(sourceWidth: w, sourceHeight: h))
                #expect(!model.inspectorEdits(of: ManualAdjustments.identity.settingGeometry(native), for: frame).isCropped)
            }
        }
        let fifteen = try fit(15), across = 1.5 / Float(width), down = 1 / Float(height)
        let trimmed = try GeometrySettings.CropRect(x: fifteen.x + across, y: fifteen.y + down,
                                                    width: fifteen.width - 2 * across, height: fifteen.height - 2 * down)
        let trimmedTurn = try GeometrySettings(crop: trimmed, straighten: 15)
        step { model.setGeometry(trimmedTurn, for: frame) }
        #expect(items() == [.crop, .slider(.geometry(.straighten))])
        step { model.clearInspectorEdit(.slider(.geometry(.straighten)), for: frame) }
        let kept = geometry().crop
        #expect(geometry().straighten == 0 && items() == [.crop])
        #expect(max(abs(kept.x - trimmed.x), abs(kept.y - trimmed.y), abs(kept.width - trimmed.width), abs(kept.height - trimmed.height)) < 1e-6)

        // The rest is solved once a turn: asked again for the same turn, at any crop, it is the memo's.
        let turned = try GeometrySettings(crop: cut, straighten: 15)
        let rest = model.restingCrop(of: turned, for: frame)
        #expect(CropInteraction.isFit(rest, try fit(15)))
        #expect(model.restingCropMemo?.turn == turned.settingCrop(.full))
        #expect(model.restingCrop(of: turned.settingCrop(.full), for: frame) == rest)
    }

    /// Clear on Crop's Perspective face brings the Transform sliders back as they were, keystone and all: while Constrain to
    /// Image is on, a crop fitted to the 4-Corner warp is kept inside the picture the sliders leave, only shrinking; with the
    /// constraint off it is left as it was (Kody on #142).
    @Test func clearingAWarpKeepsTheCropInsideTheSlidersPicture() async throws {
        let (model, frame, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let undo = try ready(model, frame)
        let (width, height) = FrameAspect.sourceDimensions(for: frame)
        func covered(_ geometry: GeometrySettings) throws -> Bool {
            try ResolvedGeometry(geometry, sourceWidth: width, sourceHeight: height, applyCrop: false).containsCrop(geometry.crop)
        }
        func step(_ change: () -> Void) {
            undo.beginUndoGrouping()
            change()
            undo.endUndoGrouping()
        }
        // A keystone on the sliders, then a 4-Corner warp over them with the crop fitted to the warp's picture, which the
        // sliders' keystone leaves uncovered.
        let quad = try GeometrySettings.CornerQuad(topLeft: MaskPoint(x: 0.1, y: 0.05), topRight: MaskPoint(x: 0.9, y: 0),
                                                   bottomRight: MaskPoint(x: 1, y: 1), bottomLeft: MaskPoint(x: 0, y: 1))
        let fitted = try GeometrySettings(perspective: GeometrySettings.Perspective(vertical: 60), warpMode: .quad(quad))
            .constrained(sourceWidth: width, sourceHeight: height)
        #expect(!fitted.crop.isFull)
        #expect(try covered(fitted))
        let sliders = try fitted.settingWarpMode(.sliders)
        #expect(try !covered(sliders))

        step { model.setGeometry(fitted, for: frame) }
        step { model.clearWarp(for: frame) }
        let cleared = model.geometrySettings(for: frame)
        #expect(cleared.warpMode == .sliders && cleared.perspective == sliders.perspective && cleared.constrainToImage)
        #expect(try covered(cleared))
        #expect(cleared.crop.width <= fitted.crop.width && cleared.crop.height <= fitted.crop.height)
        undo.undo()
        #expect(model.geometrySettings(for: frame) == fitted)

        // With the constraint off the crop is left where it was, as the switch leaves it.
        step { model.setConstrainToImage(false, for: frame) }
        step { model.clearWarp(for: frame) }
        #expect(model.geometrySettings(for: frame).warpMode == .sliders && model.geometrySettings(for: frame).crop == fitted.crop)

        // A crop the sliders' picture covers stays exactly as it is, whatever its shape: the agent may set one that is not its
        // lock's, and an untouched 4-Corner cleared, by its button or from Edits, leaves it, where fitting it would cut it to
        // 3:2 (Devin on #142).
        let framing = try GeometrySettings.CropRect(x: 0.3, y: 0.2, width: 0.4, height: 0.6)
        let untouched = try GeometrySettings(crop: framing, warpMode: .quad(CropInteraction.defaultQuad()))
        #expect(untouched.aspectLock == .original && untouched.constrainToImage)
        #expect(untouched.constrained(sourceWidth: width, sourceHeight: height).crop != framing)
        for clear in [{ model.clearWarp(for: frame) }, { model.clearInspectorEdit(.warp, for: frame) }] {
            step { model.setGeometry(untouched, for: frame) }
            step(clear)
            #expect(model.geometrySettings(for: frame).warpMode == .sliders && model.geometrySettings(for: frame).crop == framing)
        }
    }

    /// A black-and-white stock has no balance to turn: Color is Vibrance and Saturation alone, unless the frame keeps a balance
    /// from a colour stock, which stays where Edits' lines for it lead.
    @Test func aBlackAndWhiteStockShowsTheBalanceTheFrameKeeps() {
        let color = AdjustInspectorTab.color
        #expect(color.sliderRuns.first?.allSatisfy(AdjustInspectorTab.isBalance) == true)
        #expect(color.sliderRuns(monochrome: false, keepsBalance: false) == color.sliderRuns)
        #expect(color.sliderRuns(monochrome: true, keepsBalance: false) == [AdjustInspectorTab.colorPresence.map(ManualAdjustments.Slider.presence)])
        #expect(color.sliderRuns(monochrome: true, keepsBalance: true) == color.sliderRuns)
        // Light's and Detail's have no balance to leave out.
        for tab in [AdjustInspectorTab.light, .detail] {
            #expect(tab.sliderRuns(monochrome: true, keepsBalance: false) == tab.sliderRuns)
        }
    }

    /// Reset Color clears Color's page, its balance with Vibrance and Saturation, and Reset Detail the three of Detail's, each
    /// leaving the other and everything else.
    @Test func resetColorAndResetDetailClearTheirOwnPages() async throws {
        let (model, frame, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let undo = try ready(model, frame)
        model.manualEdits[frame.url]?.adjustments = try ManualAdjustments(exposureEV: 0.35)
            .settingPresence(Presence([.clarity: 10, .texture: 5, .vibrance: 8, .saturation: -4])).setting(.balance(.warmth), to: 6)
        #expect(InspectorMenus.canReset(page: .color, frame, model: model) && InspectorMenus.canReset(page: .detail, frame, model: model))
        undo.beginUndoGrouping()
        model.resetColor(for: frame)
        undo.endUndoGrouping()
        var values = model.manualAdjustments(for: frame)
        #expect(AdjustInspectorTab.color.sliders.allSatisfy { values.value(for: $0) == 0 })
        #expect(values.presence.clarity == 10 && values.presence.texture == 5 && values.exposureEV == 0.35)
        #expect(undo.undoActionName == "Adjust Frame")
        #expect(!InspectorMenus.canReset(page: .color, frame, model: model))
        undo.beginUndoGrouping()
        model.resetDetail(for: frame)
        undo.endUndoGrouping()
        values = model.manualAdjustments(for: frame)
        #expect(AdjustInspectorTab.detail.sliders.allSatisfy { values.value(for: $0) == 0 } && values.exposureEV == 0.35)
        #expect(undo.undoActionName == "Adjust Frame")
        undo.undo()
        #expect(model.manualAdjustments(for: frame).presence.clarity == 10)
        undo.undo()
        #expect(model.manualAdjustments(for: frame).presence.vibrance == 8 && model.manualAdjustments(for: frame).balance.warmth == 6)
    }

    /// A click on the spine opens its page and takes no keyboard: the arrows still go from frame to frame.
    @Test func clickingTheSpineKeepsFrameNavigationOnThePhotograph() async throws {
        struct FrameAndSpine: View {
            let roll: Roll
            let frame: Frame

            var body: some View {
                HStack(spacing: 0) {
                    FrameView(roll: roll, frame: frame).frame(width: 240)
                    AdjustSpine(frame: frame)
                }
            }
        }

        let (model, frame, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let preferred = model.adjustTab
        defer { model.adjustTab = preferred }
        model.openFrame()
        model.adjustTab = .light
        let roll = try #require(model.roll)
        let height: CGFloat = 560, x = 240 + Graphite.Metric.adjustSpine / 2
        let (window, host) = ContextMenuTests.window(FrameAndSpine(roll: roll, frame: frame).environment(model),
                                                     size: NSSize(width: 240 + Graphite.Metric.adjustSpine, height: height))
        defer { window.close() }
        // Color is the spine's second item from its top, and Edits its last, at its foot.
        let color = height - AdjustSpine.lensInset - AdjustSpine.itemHeight * 1.5
        for (y, page) in [(color, AdjustInspectorPage.focus(.color)), (AdjustSpine.itemHeight / 2, .edits), (color, .focus(.color))] {
            try ContextMenuTests.click(.leftMouseDown, at: NSPoint(x: x, y: y), in: window)
            ContextMenuTests.settle(host)
            #expect(model.inspectorNavigation.page == page)
        }
        let right = String(UnicodeScalar(NSRightArrowFunctionKey)!)
        let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.function],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: right, charactersIgnoringModifiers: right, isARepeat: false, keyCode: 124))
        window.sendEvent(key)
        ContextMenuTests.settle(host)
        #expect(model.shownFrame?.url == roll.frames[1].url)
        #expect(model.inspectorNavigation.page == .focus(.color))
    }

    /// Edits has no control of its own: it lists, and a line's jump opens the page that has the control, where its slider is
    /// the one moved.
    @Test func editsHoldsNoSliderAndAJumpMountsThePageOfItsRow() async throws {
        let (model, frame, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let tab = model.adjustTab, shown = model.isAdjustmentsShown
        defer { model.adjustTab = tab; model.isAdjustmentsShown = shown }
        model.openFrame()
        let verified = try SourceDigests.shared.digest(of: frame.url)
        model.manualReadySources[frame.url] = verified
        model.record(FrameMeasurement(analysis: ExposureAnalysis(meanStops: 0.3, validWeight: 1), source: verified.source), for: frame)
        model.manualEdits[frame.url] = try edit(on: frame)
        model.manualEdits[frame.url]?.adjustments = try ManualAdjustments(exposureEV: 0.3)
            .settingPresence(Presence([.clarity: 10])).setting(.lens(.greenAmount), to: 7)
        model.showInspectorEdits()
        #expect(model.canAdjust(frame) && model.isAdjustmentsShown)

        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Graphite.Metric.adjustPanelWidth, height: 1100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: ManualAdjustmentsView(frame: frame).environment(model))
        let root = try #require(window.contentView)
        func controls(_ group: AdjustmentSliderGroup) -> [AdjustmentSliderControl] {
            root.layoutSubtreeIfNeeded()
            return AdjustmentSliderControl.sliders(in: group, under: root)
        }
        try await Task.sleep(for: .milliseconds(120))
        #expect(controls(.light).isEmpty && controls(.lens).isEmpty)
        #expect(model.inspectorEdits(for: frame).count == 3)
        #expect(model.inspectorEditLines(in: .detail, of: model.inspectorEdits(for: frame), for: frame).map(\.title) == ["Clarity"])

        // Clarity's line: Detail's page, its three rows and no other focus's.
        model.revealInspectorEdit(InspectorDestination(.slider(.presence(.clarity))))
        #expect(model.openAdjustSection == .detail && model.inspectorNavigation.destination == .slider(.presence(.clarity)))
        for _ in 0..<200 where controls(.light).count != 3 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(controls(.light).map(\.spec.title) == ["Texture", "Clarity", "Dehaze"])
        #expect(controls(.lens).isEmpty)

        // Green Amount's: Lens's page, where the slider under the name is the one that moves it.
        model.revealInspectorEdit(InspectorDestination(.slider(.lens(.greenAmount))))
        #expect(model.openAdjustSection == .lens)
        for _ in 0..<200 where controls(.lens).isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(controls(.light).isEmpty)
        let green = try #require(controls(.lens).first { $0.spec == .lensAmount(.greenAmount) })
        #expect(green.accessibilityPerformIncrement())
        #expect(model.manualAdjustments(for: frame).lens.defringe.greenAmount == 8)

        // A mask's: its page with the mask selected, on the face that says what it does.
        let mask = Self.mask()
        let masked = try model.manualAdjustments(for: frame).settingMasks(MaskSet(masks: [mask]))
        model.manualEdits[frame.url]?.adjustments = masked
        model.maskEditor.face = .area
        model.revealInspectorEdit(.mask(mask.id))
        #expect(model.openAdjustSection == .masks && model.maskEditor.selection?.mask == mask.id && model.maskEditor.face == .adjust)
        // And Crop's on the face that has it.
        model.revealInspectorEdit(.warp)
        #expect(model.openAdjustSection == .crop && model.cropFace == .perspective && model.inspectorNavigation.destination == .warp)
        model.revealInspectorEdit(.slider(.geometry(.straighten)))
        #expect(model.cropFace == .crop)
        model.revealInspectorEdit(InspectorDestination(.constrainToImage))
        #expect(model.cropFace == .crop && model.inspectorNavigation.destination == .constrainToImage)
        // Distortion's line: Lens's page, for its switch.
        model.revealInspectorEdit(InspectorDestination(.distortion))
        #expect(model.openAdjustSection == .lens && model.inspectorNavigation.destination == .distortion)
    }

    // MARK: The Masks tab's words

    private static func mask(components: Int = 1, values: ManualAdjustments = .identity, amount: Float = 1, isEnabled: Bool = true) -> Mask {
        let shape = MaskComponent(shape: .linear(.init(full: MaskPoint(x: 0.5, y: 0), zero: MaskPoint(x: 0.5, y: 0.5))))
        return Mask(isEnabled: isEnabled, components: Array(repeating: shape, count: components), amount: amount, adjustments: values)
    }

    /// What VoiceOver says of a row after its name.
    @Test func aRowsSpokenValueSaysWhetherItIsSelectedAndOn() {
        #expect(MaskSummary.spoken(Self.mask(), isSelected: true, status: nil) == "Selected, on, Linear gradient")
        #expect(MaskSummary.spoken(Self.mask(isEnabled: false), isSelected: false, status: nil) == "off, Linear gradient")
        let status = SmartRowStatus.stale(.sky)
        #expect(MaskSummary.spoken(Self.mask(), isSelected: false, status: status) == "on, \(status.text)")
    }

    @Test func aMasksRowSaysItsBalance() {
        var mask = Self.mask()
        mask.balance = MaskBalance(warmth: -40, magenta: 12)
        let warmth = AdjustmentSliderSpec.maskBalance(.warmth).formatted(-40), magenta = AdjustmentSliderSpec.maskBalance(.magenta).formatted(12)
        #expect(MaskSummary.line(for: mask) == "Warmth \(warmth), Magenta \(magenta)")
    }

    @Test func aMasksRowSaysWhatItDoes() throws {
        #expect(MaskSummary.line(for: Self.mask()) == "Linear gradient")
        #expect(MaskSummary.line(for: Self.mask(components: 3)) == "Linear gradient and 2 more")
        let exposure = AdjustmentSliderSpec.light(.exposure).formatted(-0.6), shadows = AdjustmentSliderSpec.light(.shadows).formatted(25)
        #expect(MaskSummary.line(for: Self.mask(values: try ManualAdjustments(exposureEV: -0.6))) == "Exposure \(exposure)")
        #expect(MaskSummary.line(for: Self.mask(values: try ManualAdjustments(exposureEV: -0.6, shadows: 25))) == "Exposure \(exposure), Shadows \(shadows)")
        // Amount counts only where there is something for it to scale.
        #expect(MaskSummary.line(for: Self.mask(values: try ManualAdjustments(shadows: 25), amount: 0.5)) == "Shadows \(shadows), Amount 50")
        #expect(MaskSummary.line(for: Self.mask(amount: 0.5)) == "Linear gradient")
        let frame = try MaskFrame(orientation: 1, width: 600, height: 400, decoder: .apple, lensCorrection: true)
        #expect(MaskSummary.line(for: Mask(components: [MaskComponent(shape: .brush(BrushPaint(frame: frame)))])) == "Brush strokes")
        // With nothing moved it says what the mask is, at any Amount.
        #expect(MaskSummary.line(for: Self.mask(amount: 0)) == "Linear gradient")
        #expect(MaskSummary.title(of: .smart(SmartSelection(kind: .sky))) == "Sky")
    }

    /// The selected mask's panel has two faces, what the mask does and where it reaches: what it does at first, and the face
    /// is the panel's own, kept when the tool and the selection are put down.
    @Test func theSelectedMasksPanelHasTwoFaces() async throws {
        let (model, _, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let editor = model.maskEditor
        #expect(editor.face == .adjust)
        editor.face = .area
        // Another frame, or the page left, puts down the tool and the selection, not how the panel was left.
        editor.reset()
        #expect(editor.face == .area)
    }

    @Test func aTileIsLiveForTheBrushAndTheGradients() {
        #expect(MaskTile.linear.tool == .linear && MaskTile.radial.tool == .radial && MaskTile.brush.tool == .brush)
        for tile in [MaskTile.subject, .sky, .person, .background] {
            #expect(tile.tool == nil, "\(tile)")
        }
        // Chosen while its tool is in hand for a new mask, not while adding to one.
        #expect(MaskCopy.isChosen(.linear, tool: .linear, operation: nil))
        #expect(!MaskCopy.isChosen(.linear, tool: .radial, operation: nil))
        #expect(!MaskCopy.isChosen(.linear, tool: .linear, operation: .subtract))
        #expect(!MaskCopy.isChosen(.sky, tool: nil, operation: nil))
    }

    @Test func theTabsWordsAndTheToolsActionNames() {
        #expect(MaskCopy.needsUpdate.contains("Update Automatic Baseline"))
        #expect(MaskEditor.Tool.linear.actionName(adding: nil) == "Add Linear Gradient")
        #expect(MaskEditor.Tool.radial.actionName(adding: .intersect) == "Intersect Radial")
    }

    private func defaults() -> UserDefaults { ScratchDefaults() }

    @Test func thereAreEightFocusesInTheSpinesOrder() {
        #expect(AdjustInspectorTab.allCases == [.light, .color, .detail, .curve, .masks, .remove, .crop, .lens])
        #expect(AdjustInspectorTab.groups == [[.light, .color, .detail, .curve], [.masks, .remove], [.crop, .lens]])
        #expect(AdjustInspectorTab.allCases.map(\.title) == ["Light", "Color", "Detail", "Curve", "Masks", "Remove", "Crop", "Lens"])
        // Every focus is stored by a name of its own, which a launch reads back.
        #expect(AdjustInspectorTab.allCases.allSatisfy { AdjustInspectorTab(rawValue: $0.rawValue) == $0 })
        #expect(Set(AdjustInspectorTab.allCases.map(\.symbol)).count == 8)
    }

    /// The whole picture's sliders are on three pages, each once: Light's six; Color's balance, then Presence's two of the
    /// print's colour; Detail's three of the scene's. The histogram is at the head of those three and of no other.
    @Test func lightColorAndDetailShareTheWholePicturesSliders() {
        #expect(AdjustInspectorTab.light.sliders == ManualAdjustments.Control.allCases.map(ManualAdjustments.Slider.light))
        #expect(AdjustInspectorTab.color.sliders.map(\.title) == ["Warmth", "Magenta", "Vibrance", "Saturation"])
        #expect(AdjustInspectorTab.detail.sliders.map(\.title) == ["Texture", "Clarity", "Dehaze"])
        let all = AdjustInspectorTab.allCases.flatMap(\.sliders)
        #expect(Set(all).count == all.count)
        #expect(Set(all) == Set(ManualAdjustments.Control.allCases.map(ManualAdjustments.Slider.light)
            + PrintBalance.Control.allCases.map(ManualAdjustments.Slider.balance) + Presence.Control.allCases.map(ManualAdjustments.Slider.presence)))
        for tab in AdjustInspectorTab.allCases {
            #expect(tab.sliders.allSatisfy { AdjustInspectorTab.focus(of: $0) == tab }, "\(tab)")
            // A page lays out every slider of its focus, in the focus's order.
            #expect(tab.sliderRuns.flatMap { $0 } == tab.sliders, "\(tab)")
            #expect(tab.showsHistogram == !tab.sliders.isEmpty, "\(tab)")
            #expect(ManualAdjustmentsView.showsHistogram(.focus(tab)) == tab.showsHistogram)
        }
        #expect(!ManualAdjustmentsView.showsHistogram(.edits))
        #expect(AdjustInspectorTab.focus(of: .lens(.vignette)) == .lens && AdjustInspectorTab.focus(of: .geometry(.straighten)) == .crop)
    }

    @Test func theOldBoolIsReadOnceAndMoved() throws {
        // A last session on Curve.
        let curve = defaults()
        curve.set(true, forKey: AdjustInspectorTab.legacyCurvesKey)
        #expect(AdjustInspectorTab.stored(in: curve) == .curve)
        #expect(curve.string(forKey: AdjustInspectorTab.storageKey) == "curve")
        #expect(curve.object(forKey: AdjustInspectorTab.legacyCurvesKey) == nil)
        // Read once: nothing brings it back or lets it speak again.
        curve.set(false, forKey: AdjustInspectorTab.legacyCurvesKey)
        #expect(AdjustInspectorTab.stored(in: curve) == .curve)
        #expect(curve.object(forKey: AdjustInspectorTab.legacyCurvesKey) != nil)

        // A last session on Light.
        let light = defaults()
        light.set(false, forKey: AdjustInspectorTab.legacyCurvesKey)
        #expect(AdjustInspectorTab.stored(in: light) == .light)
        #expect(light.string(forKey: AdjustInspectorTab.storageKey) == "light")
        #expect(light.object(forKey: AdjustInspectorTab.legacyCurvesKey) == nil)
    }

    @Test func aFreshInstallOpensOnLightAndTheNewKeyWins() throws {
        let fresh = defaults()
        #expect(AdjustInspectorTab.stored(in: fresh) == .light)
        #expect(fresh.string(forKey: AdjustInspectorTab.storageKey) == nil)

        let both = defaults()
        both.set("lens", forKey: AdjustInspectorTab.storageKey)
        both.set(true, forKey: AdjustInspectorTab.legacyCurvesKey)
        #expect(AdjustInspectorTab.stored(in: both) == .lens)

        let unknown = defaults()
        unknown.set("ranges", forKey: AdjustInspectorTab.storageKey)
        #expect(AdjustInspectorTab.stored(in: unknown) == .light)
    }

    @Test func thePickerOffersThePlansTiles() {
        // Three that are drawn and four that are found: every tile in one group or the other, and none left over.
        #expect(MaskTile.draw == [.brush, .linear, .radial])
        #expect(MaskTile.find == [.subject, .sky, .person, .background])
        #expect(MaskTile.draw + MaskTile.find == MaskTile.allCases)
        #expect(MaskTile.draw.allSatisfy { $0.tool != nil } && MaskTile.find.allSatisfy { $0.smartKind != nil })
        #expect(MaskTile.allCases.map(\.title) == ["Brush", "Linear", "Radial", "Subject", "Sky", "Person", "Background"])
        #expect(MaskTile.sky.accessibilityLabel == "Add sky mask")
        #expect(MaskTile.linear.accessibilityLabel == "Add linear gradient mask")
    }

    @Test func aTileSaysItsKeyOrWhatTheFrameWaitsFor() {
        #expect(MaskTile.brush.help(preparing: nil) == "Paint a mask. K.")
        #expect(MaskTile.linear.help(preparing: nil) == "Draw a linear gradient. M.")
        #expect(MaskTile.radial.help(preparing: nil) == "Draw a radial gradient. Shift-M.")
        #expect(MaskTile.sky.help(preparing: nil) == "Find the sky and mask it.")
        for tile in MaskTile.allCases {
            #expect(tile.help(preparing: "Balancing roll…") == "Balancing roll…")
        }
    }

    /// A row bound to something other than the frame's Light values, whose default is not zero.
    @Test func aRowOfAnySpecResetsToItsOwnDefaultInOneGesture() async throws {
        @MainActor final class Bound {
            var value: Float = 150
            var gestures: [String] = []
        }
        let (model, _, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let bound = Bound()
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView:
            ManualAdjustmentRow(spec: .maskAmount, help: "Scales the mask's sliders.",
                                value: Binding(get: { bound.value }, set: { bound.value = $0 }), snapshot: 1,
                                beginGesture: { bound.gestures.append("begin") }, endGesture: { bound.gestures.append("end") })
                .environment(model))
        let root = try #require(window.contentView)
        var found: AdjustmentSliderControl?
        for _ in 0..<200 where found == nil {
            root.layoutSubtreeIfNeeded()
            found = AdjustmentSliderControl.sliders(in: .mask, under: root).first
            try await Task.sleep(for: .milliseconds(10))
        }
        let slider = try #require(found)
        #expect(slider.spec == .maskAmount && slider.minValue == 0 && slider.maxValue == 200 && slider.doubleValue == 150)
        #expect(slider.accessibilityLabel() == "Amount" && slider.accessibilityValueDescription() == 150.formatted())

        let click = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: slider.convert(NSPoint(x: 20, y: 12), to: nil), modifierFlags: [],
                                                    timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 2, pressure: 1))
        slider.mouseDown(with: click)
        #expect(bound.value == 100)
        #expect(bound.gestures == ["begin", "end"])
        // Back at its default a reset is nothing, and no undo step.
        slider.mouseDown(with: click)
        #expect(bound.gestures == ["begin", "end"])
    }

    /// Light's page is its six and no other focus's, Exposure first with its scale; Color's and Detail's are theirs.
    @Test func lightDrawsAnExposureScaleThenItsSixAndTheOtherPagesTheirOwn() async throws {
        let (model, frame, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let tab = model.adjustTab
        defer { model.adjustTab = tab }
        model.adjustTab = .light
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Graphite.Metric.adjustPanelWidth, height: 1100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: ManualAdjustmentsView(frame: frame).environment(model))
        let root = try #require(window.contentView)
        func sliders() -> [AdjustmentSliderControl] {
            root.layoutSubtreeIfNeeded()
            return AdjustmentSliderControl.sliders(in: .light, under: root)
        }
        func shows(_ wanted: [ManualAdjustments.Slider]) async throws {
            let specs = wanted.map { AdjustmentSliderSpec.light($0) }
            for _ in 0..<200 where sliders().map(\.spec) != specs { try await Task.sleep(for: .milliseconds(10)) }
            #expect(sliders().map(\.spec) == specs)
            #expect(sliders().map { $0.accessibilityLabel() } == wanted.map(\.title))
            #expect(sliders().map { $0.accessibilityValueDescription() } == wanted.map { AdjustmentSliderSpec.light($0).spoken(0) })
            let frames = sliders().map(Self.frame(of:))
            #expect(zip(frames, frames.dropFirst()).allSatisfy { $0.minY > $1.minY })
            #expect(sliders().allSatisfy { !$0.isEnabled })
        }

        try await shows(AdjustInspectorTab.light.sliders)
        let exposure = try #require(sliders().first)
        #expect(exposure.showsEVScale && exposure.accessibilityValueDescription() == "0.00 EV")
        #expect(sliders().dropFirst().allSatisfy { !$0.showsEVScale })
        #expect(Self.frame(of: exposure).width < Graphite.Metric.adjustColumn)
        #expect(sliders().dropFirst().allSatisfy { abs(Self.frame(of: $0).width - Graphite.Metric.adjustColumn) < 0.5 })
        #expect(sliders().first?.accessibilityCustomActions()?.map(\.name) == ["Reset exposure"])

        model.openInspectorSection(.color, for: frame)
        try await shows(AdjustInspectorTab.color.sliders)
        #expect(sliders().allSatisfy { abs(Self.frame(of: $0).width - Graphite.Metric.adjustColumn) < 0.5 })
        #expect(sliders().last?.accessibilityCustomActions()?.map(\.name) == ["Reset saturation"])
        model.openInspectorSection(.detail, for: frame)
        try await shows(AdjustInspectorTab.detail.sliders)

        // Edits and the other focuses draw none of them.
        model.openInspectorEdits(for: frame)
        for _ in 0..<200 where !sliders().isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(sliders().isEmpty && model.openAdjustSection == nil)
        model.showInspector(tab: .masks)
        #expect(sliders().isEmpty && model.openAdjustSection == .masks)
        #expect(!model.canAdjust(frame))
        #expect(model.adjustPreparation(for: frame) != nil)
    }

    /// A page's sliders as they are drawn on a frame that can be adjusted: enabled together, `.` and `,` walk the page's own
    /// and wrap at its ends, and Option on a Presence slider asks for no clipping view, where Exposure's asks for clipped
    /// highlights, so a Presence drag never asks for the clipping probe.
    @Test func aReadyFramesPageIsOneWalkAndPresenceShowsNoClippingView() async throws {
        let (model, frame, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let tab = model.adjustTab
        defer { model.adjustTab = tab; model.lightClipping = nil }
        let verified = try SourceDigests.shared.digest(of: frame.url)
        model.manualReadySources[frame.url] = verified
        model.record(FrameMeasurement(analysis: ExposureAnalysis(meanStops: 0.3, validWeight: 1), source: verified.source), for: frame)
        model.manualEdits[frame.url] = try edit(on: frame)
        model.adjustTab = .light
        #expect(model.canAdjust(frame))
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Graphite.Metric.adjustPanelWidth, height: 1100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: ManualAdjustmentsView(frame: frame).environment(model))
        let root = try #require(window.contentView)
        func sliders() -> [AdjustmentSliderControl] {
            root.layoutSubtreeIfNeeded()
            return AdjustmentSliderControl.sliders(in: .light, under: root)
        }
        func ready(_ focus: AdjustInspectorTab) async throws {
            let titles = focus.sliders.map(\.title)
            for _ in 0..<200 where sliders().map(\.spec.title) != titles || !sliders().allSatisfy(\.isEnabled) {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(sliders().map(\.spec.title) == titles && sliders().allSatisfy(\.isEnabled))
        }
        func period() throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                context: nil, characters: ".", charactersIgnoringModifiers: ".", isARepeat: false, keyCode: 47))
        }

        try await ready(.light)
        let exposure = sliders()[0], whites = sliders()[4], blacks = sliders()[5]
        #expect(whites.spec.title == "Whites" && blacks.spec.title == "Blacks")
        #expect(window.makeFirstResponder(whites))
        whites.keyDown(with: try period())
        #expect(window.firstResponder === blacks)
        // Light's last goes round to its first: Color's rows are another page's.
        blacks.keyDown(with: try period())
        #expect(window.firstResponder === exposure)
        exposure.onClipping?(true)
        #expect(model.lightClipping == .highlights)
        exposure.onClipping?(false)

        for focus in [AdjustInspectorTab.color, .detail] {
            model.openInspectorSection(focus, for: frame)
            try await ready(focus)
            let first = try #require(sliders().first), last = try #require(sliders().last)
            #expect(window.makeFirstResponder(last))
            last.keyDown(with: try period())
            #expect(window.firstResponder === first, "\(focus)")
            for slider in sliders() {
                guard Presence.Control.allCases.contains(where: { slider.spec == .light(.presence($0)) }) else { continue }
                model.lightClipping = .highlights
                slider.onClipping?(true)
                #expect(model.lightClipping == nil, "\(slider.spec.title)")
            }
        }
    }

    /// The Masks page as it is drawn, with a mask selected. On the panel's Adjust face: Amount first, the six Light rows, then
    /// the mask's balance, all in the mask's group so `.` and `,` walk them, and a slider's move is one step of its own
    /// name. On its Area face the gradient's numbers, and none of the nine.
    @Test func aSelectedMasksPanelDrawsTheLightRows() async throws {
        let (model, frame, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let tab = model.adjustTab, shown = model.isAdjustmentsShown
        defer { model.maskEditor.reset(); model.adjustTab = tab; model.isAdjustmentsShown = shown }
        let verified = try SourceDigests.shared.digest(of: frame.url)
        model.manualReadySources[frame.url] = verified
        model.record(FrameMeasurement(analysis: ExposureAnalysis(meanStops: 0.3, validWeight: 1), source: verified.source), for: frame)
        model.manualEdits[frame.url] = try edit(on: frame)
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.manualUndoManager = undo
        model.selection = frame.id
        model.openFrame()
        model.adjustTab = .masks
        model.isAdjustmentsShown = true
        model.perform(.newMask(.radial))
        undo.beginUndoGrouping()
        #expect(model.placeArmedGradient())
        undo.endUndoGrouping()
        let id = try #require(model.masks(for: frame).first?.id)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 1400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: ManualAdjustmentsView(frame: frame).environment(model))
        let root = try #require(window.contentView)
        func sliders() -> [AdjustmentSliderControl] {
            root.layoutSubtreeIfNeeded()
            return AdjustmentSliderControl.sliders(in: .mask, under: root)
        }
        let shape = ["Feather", "Centre X", "Centre Y", "Width", "Height", "Angle"]
        for _ in 0..<300 where sliders().count < 9 { try await Task.sleep(for: .milliseconds(10)) }
        let titles = sliders().map(\.spec.title)
        #expect(titles == ["Amount"] + ManualAdjustments.Control.allCases.map(\.title) + ["Warmth", "Magenta"])
        for title in titles + shape {
            #expect(Self.nameWithArrow(title) + AdjustRowMetric.spacing + AdjustRowMetric.value <= Graphite.Metric.adjustColumn,
                    "\(title) takes \(Self.nameWithArrow(title))")
        }
        #expect(sliders().first?.spec == .maskAmount && sliders().first?.doubleValue == 100)
        #expect(sliders().allSatisfy { $0.isEnabled })
        // No Light slider is on screen for `.` and `,` to walk into.
        #expect(AdjustmentSliderControl.sliders(in: .light, under: root).isEmpty)

        // One real key on the Exposure slider: its value lands on the mask, as its own step, and hides the overlay meanwhile.
        let exposure = try #require(sliders().first { $0.spec.title == "Exposure" })
        undo.beginUndoGrouping()
        #expect(exposure.accessibilityPerformIncrement())
        undo.endUndoGrouping()
        #expect(model.mask(id, for: frame)?.adjustments.exposureEV == AdjustmentSliderSpec.light(.exposure).arrowStep)
        #expect(model.manualAdjustments(for: frame).exposureEV == 0.3, "the frame's own Exposure is not the mask's")
        #expect(undo.undoActionName == "Adjust Mask" && !model.maskEditor.isAdjusting)
        undo.undo()
        #expect(model.mask(id, for: frame)?.adjustments.exposureEV == 0)
        // The other face: where the mask reaches. Feather's row writes the shape, and its step is the gradient's.
        model.maskEditor.face = .area
        for _ in 0..<300 where sliders().map(\.spec.title) != shape { try await Task.sleep(for: .milliseconds(10)) }
        #expect(sliders().map(\.spec.title) == shape)
        let feather = try #require(sliders().first { $0.spec.title == "Feather" })
        #expect(feather.doubleValue == 50)
        undo.beginUndoGrouping()
        #expect(feather.accessibilityPerformDecrement())
        undo.endUndoGrouping()
        guard case .radial(let g)? = model.mask(id, for: frame)?.components[0].shape else { Issue.record("not radial"); return }
        #expect(g.feather == 49 && undo.undoActionName == "Adjust Gradient" && !model.maskEditor.isShaping)
    }

    /// Every row fits the column's 244 points (`Graphite.Metric.adjustColumn`): the page's widest row sets the whole column's
    /// width, and a row past it pushes the page's controls out of the panel. Each state of the page that adds a row, on
    /// either face of the panel.
    @Test func everyRowOfTheMasksTabFitsItsColumn() async throws {
        let (model, frame, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let tab = model.adjustTab, shown = model.isAdjustmentsShown
        defer { model.maskEditor.reset(); model.adjustTab = tab; model.isAdjustmentsShown = shown }
        let verified = try SourceDigests.shared.digest(of: frame.url)
        model.manualReadySources[frame.url] = verified
        model.record(FrameMeasurement(analysis: ExposureAnalysis(meanStops: 0.3, validWeight: 1), source: verified.source), for: frame)
        model.manualEdits[frame.url] = try edit(on: frame)
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.manualUndoManager = undo
        model.selection = frame.id
        model.openFrame()
        model.adjustTab = .masks
        model.isAdjustmentsShown = true
        _ = NSApplication.shared
        #expect(Graphite.Metric.adjustColumn == 244)
        // The wider of the panel's two faces.
        func width() -> CGFloat {
            defer { model.maskEditor.face = .adjust }
            return [MaskFace.adjust, .area].map { face in
                model.maskEditor.face = face
                let view = NSHostingView(rootView: MasksInspector(frame: frame).environment(model).fixedSize())
                view.layoutSubtreeIfNeeded()
                return view.fittingSize.width
            }.max() ?? 0
        }
        // Measured at their ideal width. The empty tab's and a tool's sentences wrap, so an ideal says nothing there.
        model.perform(.newMask(.radial))
        undo.beginUndoGrouping()
        #expect(model.placeArmedGradient())
        undo.endUndoGrouping()
        #expect(width() <= Graphite.Metric.adjustColumn, "a radial selected")
        // The tiles are in Add's popover, which a view in no window never presents, and on a frame with no mask they are the
        // tab: measured by themselves, as either holds them, the seven with their two headings.
        let tiles = NSHostingView(rootView: MaskPicker(frame: frame).environment(model).fixedSize())
        tiles.layoutSubtreeIfNeeded()
        #expect(tiles.fittingSize.width <= Graphite.Metric.adjustColumn, "the tiles take \(tiles.fittingSize.width)")
        #expect(tiles.fittingSize.width > 0)
        model.perform(.newMask(.linear))
        undo.beginUndoGrouping()
        #expect(model.placeArmedGradient())
        undo.endUndoGrouping()
        #expect(width() <= Graphite.Metric.adjustColumn, "a linear selected")
        model.maskEditor.renaming = model.maskEditor.selection?.mask
        #expect(width() <= Graphite.Metric.adjustColumn, "a name being typed")
        model.maskEditor.renaming = nil
        model.maskEditor.isOverlayOn = true
        model.maskEditor.overlayColour = .green
        defer { model.maskEditor.overlayColour = .red }
        #expect(width() <= Graphite.Metric.adjustColumn, "the longest colour")
    }
}

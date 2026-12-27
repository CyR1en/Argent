import ArgentCore
import ArgentRoll
import SwiftUI

struct ContactSheet: View {
    enum Spacing {
        static let pageTop = Graphite.Metric.edge - 14
        static let margin = Graphite.Metric.edge
        static let gutter: CGFloat = 12
        static let rowGap: CGFloat = 16
        static let top: CGFloat = 14
        static let bottom: CGFloat = 16
        static let topOverlap: CGFloat = 8
        static let bottomOverlap = Graphite.Metric.dockBand - Graphite.Metric.dockTop
        static var topFade: CGFloat { top + topOverlap }
        static var bottomFade: CGFloat { bottom + bottomOverlap }

        static func columns(fitting width: CGFloat, cell: CGFloat) -> Int {
            max(1, Int((width + gutter) / (cell + gutter)))
        }
    }

    let roll: Roll
    var marks: [URL: DevelopMark] = [:]
    var name = "Contact sheet"
    var isRollSheet = false
    @Environment(RollModel.self) private var model
    @FocusState private var focused: Bool
    @State private var grid = SheetGridController()
    @State private var width: CGFloat = 0

    var body: some View {
        let frames = model.shownFrames
        if roll.frames.isEmpty {
            NoFramesLeft(roll: roll)
        } else if frames.isEmpty, model.flagFilter != .all {
            NoShownFrames(filter: model.flagFilter)
        } else {
            sheet(frames)
        }
    }

    @ViewBuilder private func sheet(_ frames: [Frame]) -> some View {
        let geometry = SheetGeometry(width: width, targetCell: Metrics.thumbnailWidths[model.sizeStep])
        let flagged = model.flagged
        let filter = model.flagFilter
        let brackets = isRollSheet ? model.bracketMarks { filter.shows(flagged: flagged[$0] != nil) } : [:]
        // The reader stands between the scroll view and the window: without it the window's root hosting
        // view works out its whole minimum size again, the dock's narrow layouts built and all, as the
        // sheet scrolls, which cost a third of the main thread and most of the frames missed.
        GeometryReader { _ in
            SheetGrid(controller: grid, frames: width > 0 ? frames : [], geometry: geometry, sizeStep: model.sizeStep,
                      selection: model.selection, selected: model.selected, isFlagged: { flagged[$0.url] != nil },
                      mark: { marks[$0.url] }, bracket: { brackets[$0.url] ?? .none }, model: model) { frame, click in
                model.select(frame, click)
                focused = true
            } pinched: { pinch in
                if pinch > 1.2 { model.changeSize(by: 1) } else if pinch < 0.83 { model.changeSize(by: -1) }
            }
        }
        .overlay(alignment: .top) { edgeFade(height: Spacing.topFade, from: .top, to: .bottom) }
        .overlay(alignment: .bottom) { edgeFade(height: Spacing.bottomFade, from: .bottom, to: .top) }
        // The room offered, not the grid's width, which follows from it: with minimums of
        // zero the frame does not grow to fit what it measures.
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .modifier(WorkspaceNavigationKeys(surface: .sheet(grid)))
        .onKeyPress(.return) {
            guard !model.isSheetShown else { return .ignored }
            if model.acceptStockPreview() { return .handled }
            model.openFrame()
            return .handled
        }
        .onKeyPress(.escape) {
            guard !model.isSheetShown, model.hasSeveralSelected else { return .ignored }
            model.collapseSelection()
            return .handled
        }
        .onCommand(#selector(NSResponder.selectAll(_:))) { if !model.isSheetShown { model.selectAllShown() } }
        .onAppear {
            focused = true
            if isRollSheet { model.sheetGrid = grid }
        }
        .restoreWorkspaceFocus { focused = true }
        .onChange(of: width > 0) {
            if width > 0, let selection = model.selection { grid.reveal(selection, centered: true) }
        }
        .onChange(of: model.isFrameOpen) {
            guard isRollSheet, !model.isFrameOpen else { return }
            focused = true
            if width > 0, let selection = model.selection { grid.reveal(selection, centered: true, animated: true) }
        }
        .onChange(of: model.sizeStep) {
            if let selection = model.selection { grid.reveal(selection, centered: true, resizing: true) }
        }
        .onChange(of: model.flagFilter, initial: true) {
            if width > 0, let selection = model.selection { grid.reveal(selection, centered: true) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel((model.flagFilter == .all ? "\(name), \(roll.frames.count) frames"
                             : "\(name), \(model.flagFilter.title.lowercased()) frames, \(frames.count) of \(roll.frames.count) shown")
                            + (model.selectedCountText.map { ", \($0)" } ?? ""))
    }

    private func edgeFade(height: CGFloat, from: UnitPoint, to: UnitPoint) -> some View {
        let ground = model.graySurround ? Palette.gray18 : Graphite.workspace
        return LinearGradient(stops: [.init(color: ground, location: 0),
                                      .init(color: ground.opacity(0.86), location: 0.25),
                                      .init(color: ground.opacity(0.5), location: 0.5),
                                      .init(color: ground.opacity(0.14), location: 0.75),
                                      .init(color: ground.opacity(0), location: 1)],
                              startPoint: from, endPoint: to)
            .frame(height: height)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    static func accessibilityText(_ frame: Frame) -> String {
        var parts = [frame.name]
        if let merge = frame.merge { parts.append("merged frame of \(merge.members.count)") }
        if let date = frame.info.captureDate { parts.append(timeFormat.string(from: date)) }
        if let t = frame.info.exposureTime, let shutter = Self.shutterText(t) { parts.append(shutter) }
        if let f = frame.info.fNumber { parts.append(String(format: "f/%.1f", f)) }
        if let iso = frame.info.iso { parts.append("ISO \(iso)") }
        return parts.joined(separator: ", ")
    }

    static func shutterText(_ seconds: Double) -> String? {
        guard seconds.isFinite, seconds > 0 else { return nil }
        if seconds >= 1 {
            let whole = seconds.rounded()
            return abs(seconds - whole) < 0.05 ? "\(Int(whole)) seconds" : String(format: "%.1f seconds", seconds)
        }
        let reciprocal = 1 / seconds
        if abs(reciprocal - reciprocal.rounded()) < 0.05 * reciprocal { return "1/\(Int(reciprocal.rounded())) second" }
        return String(format: "%.1f seconds", seconds)
    }

    private static let timeFormat: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateStyle = .medium
        formatter.timeStyle = .medium
        return formatter
    }()
}

extension RollModel {
    /// A color for what is drawn on the sheet's own ground. No theme's text reads on the 18 percent gray, where it is black instead.
    func onSheet(_ color: Color) -> Color { graySurround ? .black : color }
}

private struct NoShownFrames: View {
    let filter: FlagFilter
    @Environment(RollModel.self) private var model

    var body: some View {
        VStack(spacing: Graphite.Metric.s) {
            Image(systemName: filter == .flagged ? "flag" : "flag.slash")
                .font(.system(size: 30, weight: .ultraLight))
                .foregroundStyle(model.onSheet(Graphite.tertiaryText))
                .padding(.bottom, Graphite.Metric.xs)
                .accessibilityHidden(true)
            Text(filter == .flagged ? "No flagged frames" : "No unflagged frames")
                .font(Graphite.Typeface.panelTitle)
                .foregroundStyle(model.onSheet(Graphite.text))
                .accessibilityAddTraits(.isHeader)
            Text(filter == .flagged ? "Frames flagged with F show here." : "Every frame of the roll is flagged.")
                .font(Graphite.Typeface.body)
                .foregroundStyle(model.onSheet(Graphite.secondaryText))
            Button("Show all frames") { model.showFrames(.all) }
                .buttonStyle(.graphite(.secondary))
                .disabled(!model.canChangeFilter)
                .help("Show every frame of the roll. Control-Command-0.")
                .padding(.top, Graphite.Metric.m)
        }
        .multilineTextAlignment(.center)
        .padding(Spacing.margin)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }

    private typealias Spacing = ContactSheet.Spacing
}

private struct NoFramesLeft: View {
    let roll: Roll
    @Environment(RollModel.self) private var model

    var body: some View {
        VStack(spacing: Graphite.Metric.s) {
            Image(systemName: "film")
                .font(.system(size: 30, weight: .ultraLight))
                .foregroundStyle(model.onSheet(Graphite.tertiaryText))
                .padding(.bottom, Graphite.Metric.xs)
                .accessibilityHidden(true)
            Text("No frames in this roll")
                .font(Graphite.Typeface.panelTitle)
                .foregroundStyle(model.onSheet(Graphite.text))
                .accessibilityAddTraits(.isHeader)
            Text("Every frame of \(roll.name) has been moved out of it.")
                .font(Graphite.Typeface.body)
                .foregroundStyle(model.onSheet(Graphite.secondaryText))
            Button("Show rolls") { model.showWorkspacePage(.rolls) }
                .buttonStyle(.graphite(.secondary))
                .padding(.top, Graphite.Metric.m)
        }
        .multilineTextAlignment(.center)
        .padding(ContactSheet.Spacing.margin)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }
}

struct SheetCell: View {
    let frame: Frame
    let width: CGFloat
    let isSelected: Bool
    let isFlagged: Bool
    var mark: DevelopMark?
    var bracket = SheetBracketMark.none
    var isActive = true
    var lands = false
    let select: () -> Void
    var opens: () -> Bool = { true }
    var showMenu: () -> Void = {}
    @Environment(RollModel.self) private var model
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    var body: some View {
        #if DEBUG
        let _ = SheetProbe.cellDrawn(frame.url)
        #endif
        let isOverridden = model.hasFrameEdits(frame)
        let isAdjusted = model.hasManualAdjustments(frame)
        let insets = Self.pictureInsets(frame, geometry: model.manualAdjustments(for: frame).geometry, width: width)
        let bracket = frame.merge.map { SheetBracketMark(leading: true, trailing: true, count: $0.members.count) } ?? bracket
        VStack(alignment: .leading, spacing: SheetGeometry.labelGap) {
            FrameCell(frame: frame, width: width, stock: model.films == nil ? nil : model.workspaceStockIndex(for: frame),
                      showsBed: !model.graySurround, isActive: isActive)
                .overlay(alignment: .topLeading) {
                    if isFlagged {
                        FlagBadge(side: FlagBadge.side(forWell: width))
                            .padding(FlagBadge.side(forWell: width) / 3)
                            .offset(x: insets.horizontal, y: insets.vertical)
                            .transition(.lands)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if let mark {
                        DevelopMarkBadge(mark: mark, side: FlagBadge.side(forWell: width))
                            .padding(FlagBadge.side(forWell: width) / 3)
                            .offset(x: -insets.horizontal, y: -insets.vertical)
                            .transition(.lands)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if let merge = frame.merge {
                        MergedFramePill(count: merge.members.count)
                            .padding(MergedFramePill.inset)
                            .offset(x: insets.horizontal, y: -insets.vertical)
                    }
                }
                .animation(lands ? Graphite.Motion.land : nil, value: isFlagged)
                .animation(lands ? Graphite.Motion.land : nil, value: mark)
                .shadow(color: Color.black.opacity(isSelected ? 0.30 : isHovered ? 0.18 : 0),
                        radius: isSelected ? 8 : 5, y: isSelected ? 3 : 2)
                .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isSelected)
                .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isHovered)
                .overlay {
                    if bracket.leading || bracket.trailing {
                        SheetBracketShape(leading: bracket.leading, trailing: bracket.trailing)
                            .stroke(model.onSheet(Graphite.secondaryText), lineWidth: SheetBracketShape.lineWidth)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            fileName(isOverridden: isOverridden, isAdjusted: isAdjusted)
        }
        .frame(width: width)
        .contentShape(Rectangle())
        .onHover { hovering in isHovered = hovering }
        .onChange(of: frame.id) { isHovered = false }
        .accessibilityElement()
        .accessibilityLabel(ContactSheet.accessibilityText(frame) + (isAdjusted ? ", manually adjusted" : isOverridden ? ", own settings" : "")
                            + (isFlagged ? ", flagged" : "") + (mark == .developed ? ", developed" : mark == .failed ? ", not developed" : "")
                            + (frame.isMerged || bracket.count == 0 ? "" : ", in a bracket of \(bracket.count)"))
        .accessibilityAddTraits(isSelected ? [.isImage, .isSelected] : .isImage)
        .accessibilityHint("Opens the frame. Return or Command-Down Arrow.")
        .accessibilityAction {
            model.selection = frame.id
            model.openFrame()
        }
        .accessibilityAction(named: isSelected ? "Remove from Selection" : "Add to Selection") {
            model.select(frame, .toggle)
        }
        .accessibilityAction(named: isFlagged ? "Unflag" : "Flag") { model.toggleFlag(frame) }
        .accessibilityAction(named: "Copy Adjustments") { model.copyAdjustmentsByAction(from: frame) }
        .accessibilityAction(named: "Paste Adjustments") { model.pasteAdjustmentsByAction(to: frame) }
        .accessibilityAction(.showMenu, showMenu)
        .onTapGesture(perform: select)
        .simultaneousGesture(TapGesture(count: 2).onEnded { if opens() { model.openFrame() } })
    }

    private func fileName(isOverridden: Bool, isAdjusted: Bool) -> some View {
        let color = model.onSheet(isSelected || isHovered ? Graphite.text : Graphite.secondaryText)
        let limit = width - 4 - (isOverridden ? 11 : 0)
        let image = SheetFileName.image(frame.name, color: color, limit: limit, scale: displayScale)
        return ZStack(alignment: .leading) {
            if let image { Image(decorative: image, scale: displayScale) }
            if isOverridden {
                Circle()
                    .fill(model.onSheet(Graphite.secondaryText))
                    .frame(width: 5, height: 5)
                    .help(isAdjusted ? "This frame has its own adjustments" : "This frame has its own Rated at or Lab balance")
                    .accessibilityHidden(true)
                    .offset(x: CGFloat(image?.width ?? 0) / displayScale + 6)
            }
        }
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(model.graySurround ? Color.white.opacity(0.18) : Graphite.ink(0.13))
                    .padding(.leading, -2)
                    .padding(.trailing, isOverridden ? -13 : -2)
            }
        }
        .frame(width: width - 4, height: SheetGeometry.labelHeight, alignment: .leading)
        .padding(.horizontal, 2)
    }

    static func pictureInsets(_ frame: Frame, geometry: GeometrySettings = .identity, width: CGFloat) -> (horizontal: CGFloat, vertical: CGFloat) {
        FrameAspect.wellInsets(aspectRatio: FrameAspect.ratio(for: frame, geometry: geometry), wellWidth: width)
    }

    static func pictureInset(_ frame: Frame, width: CGFloat) -> CGFloat {
        pictureInsets(frame, width: width).horizontal
    }
}

struct FlagBadge: View {
    let side: CGFloat

    static func side(forWell width: CGFloat) -> CGFloat {
        min(25, max(20, (width * 0.085).rounded()))
    }

    @Environment(\.isOnGlass) private var isOnGlass
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: side / 4, style: .continuous)
        Image(systemName: "flag.fill")
            .font(.system(size: (side * 0.52).rounded(), weight: .semibold))
            // An inactive window's glass drops its tint; the filmstrip's plain tile keeps its colour.
            .foregroundStyle(isOnGlass || appearsActive ? Graphite.onPrimary : Graphite.text)
            .frame(width: side, height: side)
            .background { if isOnGlass { shape.fill(Graphite.primaryTop.opacity(0.94)) } }
            .glassEffect(isOnGlass ? .identity : Glass.regular.tint(Graphite.primaryTop.opacity(0.85)), in: shape)
            .glassEffectTransition(.materialize)
            .help("This frame is flagged")
            .accessibilityHidden(true)
    }
}

@MainActor enum SheetMenu {
    static func ground(model: RollModel) -> [MenuEntry] {
        MenuEntry.sections([
            show(model: model),
            size(model: model),
            [.action("sheet.pasteToShown", model.pasteToShownTitle, chord: ClipboardKeys.pasteToShown,
                     isEnabled: model.canPasteToShownFrames) { model.pasteAdjustmentsToShownFrames() }],
            [mergeBrackets(model: model)],
            files(model: model),
        ])
    }

    static func mergeBrackets(model: RollModel) -> MenuEntry {
        let refusal = model.mergeBracketsRefusal
        return .action("sheet.mergeBrackets", "Merge Brackets…", isEnabled: refusal == nil, help: refusal) { model.beginMergeBrackets() }
    }

    static func show(model: RollModel) -> [MenuEntry] {
        [.heading("sheet.show", "Show")] + FlagFilter.allCases.map { filter in
            .action("sheet.show.\(filter.rawValue)", filter.title, chord: KeyChord(filter.key.character, [.control, .command]),
                    isEnabled: model.canChangeFilter, isOn: model.flagFilter == filter) { model.showFrames(filter) }
        }
    }

    static func size(model: RollModel) -> [MenuEntry] {
        [
            .action("sheet.larger", "Larger Thumbnails", chord: KeyChord("+", [.command]), isEnabled: model.canChangeSize(by: 1)) {
                model.changeSize(by: 1)
            },
            .action("sheet.smaller", "Smaller Thumbnails", chord: KeyChord("-", [.command]), isEnabled: model.canChangeSize(by: -1)) {
                model.changeSize(by: -1)
            },
            .action("sheet.graySurround", "Gray Surround", chord: KeyChord("g", [.shift, .command]), isOn: model.graySurround) {
                model.graySurround.toggle()
            },
        ]
    }

    static func files(model: RollModel) -> [MenuEntry] {
        let onPage = model.workspacePage == .develop
        return [
            .action("sheet.develop", onPage ? DevelopPrimary.develop(count: model.framesToDevelop().count).title : "Develop…",
                    chord: KeyChord("d", [.command]), isEnabled: onPage ? model.canDevelop : model.roll != nil && !model.isScanning) {
                        model.developCommand()
                    },
            .action("sheet.showRoll", "Show Roll in Finder", isEnabled: model.roll != nil) { model.showRollInFinder() },
        ]
    }
}

#if DEBUG
@MainActor enum SheetProbe {
    static var visibleFrames: () -> [URL] = { [] }
    static var previews: [URL: (pixels: Int, time: CFTimeInterval)] = [:]
    static var films: [URL: (stock: Int, settings: DevelopSettings, time: CFTimeInterval)] = [:]
    static var cellsDrawn: [URL: Int] = [:]
    static func cellDrawn(_ frame: URL) { cellsDrawn[frame, default: 0] += 1 }

    static var visible: [URL] { visibleFrames() }
}
#endif

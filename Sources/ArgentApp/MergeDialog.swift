import AppKit
import ArgentCore
import ArgentRoll
import SwiftUI

/// The merge dialog (docs/bracket-merge-plan.md, 4.2): a Graphite card over the workspace, as the quick develop dialog is,
/// on the frames of Merge Selected Frames…, a merged frame's of Edit Merge…, or every bracket of Merge Brackets…. One
/// bracket shows its merged frame through the roll's stock, whole, its members under it with a tick and the base's pill,
/// one status line, and Merge; several are listed a row each, with Merge 3. Its state is `MergeDialog`; what it writes,
/// `RollModel.confirmMerge`.
struct MergeDialogLayer: View {
    @Environment(RollModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The picture heights `ViewThatFits` tries in turn before scrolling: full width (3:2) for landscape, capped at 380 pt
    /// for portrait so a 2:3 frame does not ask for 708 pt and collapse straight to the minimum.
    static func pictureHeights(portrait: Bool) -> [CGFloat?] {
        portrait ? [380, 300, 220] : [nil, 260, 200]
    }
    static let minimumPictureHeight: CGFloat = 160

    var body: some View {
        let dialog = model.mergeDialog
        ZStack {
            if let dialog {
                // The scrim, the scale and the motion are Quick Develop's (`QuickDevelopLayer`), whose card this is beside.
                Color.black.opacity(0.3)
                    .contentShape(Rectangle())
                    .onTapGesture { model.endMerge() }
                    .transition(.opacity)
                    .accessibilityHidden(true)
                MergeCard(dialog: dialog)
                    .id(dialog.id)
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }
        }
        .animation(reduceMotion ? nil : Graphite.Motion.panel, value: dialog?.id)
    }
}

/// The card, as one bracket or as the list of several.
private struct MergeCard: View {
    let dialog: MergeDialog
    @Environment(RollModel.self) private var model
    /// The card has the keys while it is up, so none reaches the sheet or the frame under it.
    @FocusState private var focused: Bool

    /// The mockups' card: 520 points, narrower where the workspace is.
    static let width: CGFloat = 520

    var body: some View {
        Group {
            if let index = dialog.openRow, dialog.rows.indices.contains(index) {
                let portrait = dialog.rows[index].frames.first.map { $0.info.isPortrait } ?? false
                let heights = MergeDialogLayer.pictureHeights(portrait: portrait)
                // The picture at the card's width (or 380 points tall for portrait), stepping down before scrolling at 160:
                // a short window keeps the members, the status line and Merge in sight before the picture. 160 is about the
                // tiles' height, below which the picture would be no larger.
                ViewThatFits(in: .vertical) {
                    MergeBracketCard(dialog: dialog, index: index, pictureHeight: heights[0])
                    MergeBracketCard(dialog: dialog, index: index, pictureHeight: heights[1])
                    MergeBracketCard(dialog: dialog, index: index, pictureHeight: heights[2])
                    ScrollView { MergeBracketCard(dialog: dialog, index: index, pictureHeight: MergeDialogLayer.minimumPictureHeight) }
                        .scrollBounceBehavior(.basedOnSize)
                }
            } else {
                MergeBracketsList(dialog: dialog)
            }
        }
        // The mockups' 24-point margin and 18-point corner, Quick Develop's card's.
        .padding(24)
        .frame(maxWidth: Self.width)
        .graphiteCard(cornerRadius: 18)
        .padding(.horizontal, Graphite.Metric.l)
        .padding(.vertical, Graphite.Metric.l)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onAppear { focused = true }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(dialog.kind == .brackets ? "Merge brackets" : "Merge")
        .accessibilityAddTraits(.isModal)
    }
}

// MARK: - Words

/// What the dialog says of a bracket, in the plan's words (docs/bracket-merge-plan.md, 2 and 4.2).
@MainActor enum MergeWords {
    /// "DSC04101 to DSC04103"; one name for a bracket of one.
    static func range(_ frames: [Frame]) -> String {
        guard let first = frames.first?.name, let last = frames.last?.name else { return "" }
        return frames.count > 1 ? "\(first) to \(last)" : first
    }

    /// "4 stops apart", "1 stop apart", "2.7 stops apart": from the darkest frame taken in to the brightest, to a tenth.
    static func apart(_ stops: [Double]) -> String {
        guard let low = stops.min(), let high = stops.max() else { return "" }
        let span = ((high - low) * 10).rounded() / 10
        let number = span == span.rounded() ? String(Int(span)) : String(format: "%.1f", span)
        return span == 1 ? "1 stop apart" : "\(number) stops apart"
    }

    /// Each frame's exposure over the base's: measured once planned, from headers before.
    static func stops(of row: MergeRow) -> [URL: Double] {
        if let plan = row.plan {
            // By name: the plan's members are the frames asked for, which a caller may name by another path.
            let recorded = Dictionary(plan.document.members.map { ($0.fileName, $0.exposureStops) }, uniquingKeysWith: { first, _ in first })
            return Dictionary(row.frames.map { ($0.url, recorded[$0.url.lastPathComponent] ?? 0) }, uniquingKeysWith: { first, _ in first })
        }
        let exposures = row.frames.map { BracketFinder.exposure($0.info) ?? 0 }
        let base = row.askedBase.flatMap { url in row.frames.firstIndex { $0.url == url } } ?? headerBase(row.frames)
        return Dictionary(uniqueKeysWithValues: zip(row.frames.map(\.url), exposures.map { $0 - exposures[base] }))
    }

    /// The base by headers while the planner has not said (`MergeRow.headerBase`).
    static func headerBase(_ frames: [Frame]) -> Int { MergeRow.headerBase(frames) }

    /// The included frames' stops, for "4 stops apart".
    static func includedStops(of row: MergeRow) -> [Double] {
        let stops = stops(of: row)
        let included = row.frames.filter { row.isIncluded($0.url) }
        return (included.isEmpty ? row.frames : included).compactMap { stops[$0.url] }
    }

    /// "Merge 3 frames", "Edit DSC04101-merged".
    static func title(_ dialog: MergeDialog, row: MergeRow) -> String {
        if let editing = dialog.editing { return "Edit \(editing.name)" }
        return "Merge \(RollModel.framesText(row.includedCount))"
    }

    /// "Lining up 3 frames…", and for Merge Brackets… "Lining up brackets… 2 of 3".
    static func liningUp(_ dialog: MergeDialog, row: MergeRow) -> String {
        "Lining up \(RollModel.framesText(row.frames.count))…"
    }

    /// "DSC04101 to DSC04103 · 4 stops apart · Portra 400": the frames, how far apart those taken in are, and the stock the
    /// base prints through (or the merged frame's own in Edit Merge), which the merged frame starts from.
    static func subtitle(_ row: MergeRow, model: RollModel) -> String {
        var parts = [range(row.frames), apart(includedStops(of: row))]
        let target: Frame?
        if let editing = model.mergeDialog?.editing {
            target = model.roll?.frames.first { $0.url == editing.url } ?? editing
        } else if let base = row.base ?? row.frames.first?.url,
                  let frame = row.frames.first(where: { $0.url == base }) ?? row.frames.first {
            target = model.roll?.frames.first { $0.url == frame.url } ?? frame
        } else {
            target = nil
        }
        if let target, let stock = model.stock(for: target) {
            parts.append(stock.displayName)
        }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// "−2 EV · 1/2000 s", or "Left out" for a member the planner left out, whose tile's help says why.
    static func memberCaption(_ frame: Frame, stops: Double, leftOut: Bool) -> String {
        if leftOut { return "Left out" }
        return [RollModel.stopsText(stops), frame.info.exposureTime.flatMap(RollHeading.shutter)].compactMap { $0 }.joined(separator: " · ")
    }

    /// The one status line: "Frames line up", "Lined up from a hand-held bracket", "Movement in 2 places follows the base";
    /// the refusal in its place; "Lining up 3 frames…" while the planner works, with its count of frames read.
    static func status(_ dialog: MergeDialog, row: MergeRow) -> String {
        if let refusal = row.refusal { return refusal }
        if row.phase == .planning || row.plan == nil {
            if let progress = row.progress, progress.total > 0, progress.done < progress.total {
                return "Lining up \(RollModel.framesText(row.frames.count))… \(progress.done) of \(progress.total) read"
            }
            return liningUp(dialog, row: row)
        }
        return row.plan?.status.line ?? ""
    }

    /// The picture's tag: "All 3 frames", "2 of 3 frames", "DSC04102 alone", "Movement shown"; nothing while the base's
    /// picture stands in for the merge.
    static func pictureTag(_ dialog: MergeDialog, row: MergeRow) -> String? {
        if let url = dialog.held, row.held[url] != nil, let frame = row.frames.first(where: { $0.url == url }) { return "\(frame.name) alone" }
        guard row.picture != nil else { return nil }
        if dialog.showsMoved, row.moved != nil { return "Movement shown" }
        let included = row.includedCount
        return included == row.frames.count ? "All \(RollModel.framesText(included))" : "\(included) of \(RollModel.framesText(row.frames.count))"
    }

    /// The silver button: "Merge"; "Merge 3", counting the brackets ticked; "Done" for Edit Merge and a bracket opened from
    /// Merge Brackets…'s list.
    static func primary(_ dialog: MergeDialog) -> String {
        if dialog.isEditing { return "Done" }
        guard dialog.kind == .brackets else { return "Merge" }
        if dialog.openRow != nil { return "Done" }
        let ticked = dialog.tickedRows.count
        return ticked == 0 ? "Merge" : "Merge \(ticked)"
    }

    /// "3 brackets · 11 frames in Kyoto, day 2".
    static func listSubtitle(_ dialog: MergeDialog, model: RollModel) -> String {
        let brackets = dialog.rows.count == 1 ? "1 bracket" : "\(dialog.rows.count) brackets"
        let frames = RollModel.framesText(dialog.rows.reduce(0) { $0 + $1.frames.count })
        return "\(brackets) · \(frames)" + (model.roll.map { " in \($0.name)" } ?? "")
    }

    /// "Lining up brackets… 2 of 3" while the planner works down the list.
    static func listStatus(_ dialog: MergeDialog) -> String? {
        guard let planning = dialog.planningRow, !dialog.isPlanned else { return nil }
        return "Lining up brackets… \(planning + 1) of \(dialog.rows.count)"
    }

    /// "24 frames become 16. The RAW files stay in the roll."
    static func footnote(_ dialog: MergeDialog, model: RollModel) -> String {
        let ticked = dialog.tickedRows, now = model.roll?.frames.count ?? 0
        guard !ticked.isEmpty else { return "The RAW files stay in the roll." }
        let after = now - ticked.reduce(0) { $0 + $1.frames.count } + ticked.count
        return "\(RollModel.framesText(now)) become \(after). The RAW files stay in the roll."
    }

    /// A row of Merge Brackets…: "3 frames · 4 stops apart · hand-held", a member left out named; the refusal in its place;
    /// "waiting" and "lining up…" before.
    static func rowDetail(_ row: MergeRow) -> String {
        if let refusal = row.refusal, row.phase == .refused { return refusal }
        var parts = [RollModel.framesText(row.includedCount), apart(includedStops(of: row))]
        switch row.phase {
        case .waiting: parts.append("waiting")
        case .planning: parts.append("lining up…")
        case .planned, .replanning, .refused:
            if let plan = row.plan {
                parts.append(lineUpWord(plan.status))
                parts += plan.leftOut.map { "\($0.name) left out" }
            }
        }
        return parts.joined(separator: " · ")
    }

    /// The row's word for how its frames line up, as Merge Brackets… lists it: "on a tripod", "hand-held", "movement
    /// follows the base".
    static func lineUpWord(_ status: MergePlanner.Status) -> String {
        switch status {
        case .linedUp: "on a tripod"
        case .handHeld: "hand-held"
        case .moved: "movement follows the base"
        }
    }
}

// MARK: - One bracket

/// One bracket: title, the merged picture, the members, the status line and the footer (the mockups' figure 03).
private struct MergeBracketCard: View {
    let dialog: MergeDialog
    let index: Int
    /// A height for the picture where the window is short; `nil` for the card's full width at 3:2.
    let pictureHeight: CGFloat?
    @Environment(RollModel.self) private var model

    var body: some View {
        let row = dialog.rows[index]
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: MergeWords.title(dialog, row: row))
                .font(Graphite.Typeface.panelTitle)
                .foregroundStyle(Graphite.text)
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: MergeWords.subtitle(row, model: model))
                .font(Graphite.Typeface.body)
                .foregroundStyle(Graphite.secondaryText)
                .lineLimit(1)
                .truncationMode(.middle)
                // The mockups' spacing down the card (figure 03): 6 under the title, 16 to the picture, 12 to the members,
                // 14 round the status line and 18 to the buttons.
                .padding(.top, 6)
                .padding(.bottom, 16)
            MergePicture(dialog: dialog, row: row, height: pictureHeight)
            MergeMembers(dialog: dialog, row: row)
                .padding(.top, 12)
            MergeStatusLine(dialog: dialog, row: row)
                .padding(.vertical, 14)
            SectionDivider()
            footer(row)
                .padding(.top, 18)
        }
    }


    @ViewBuilder private func footer(_ row: MergeRow) -> some View {
        let refusal = model.mergeConfirmRefusal
        HStack(spacing: Graphite.Metric.s) {
            if dialog.isEditing {
                let refusal = model.separateFromMergeDialogRefusal
                Button("Separate Frames") { model.separateFromMergeDialog() }
                    .buttonStyle(.graphite(.secondary))
                    .disabled(refusal != nil)
                    .help(refusal ?? "Make its RAW files frames of their own again. The merged frame and its adjustments go to the Trash.")
                Spacer(minLength: 0)
            } else {
                Text("The RAW files stay in the roll.")
                    .font(Graphite.Typeface.small)
                    .foregroundStyle(Graphite.tertiaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if dialog.kind != .brackets {
                Button("Cancel") { model.endMerge() }
                    .buttonStyle(.graphite(.secondary))
                    .keyboardShortcut(.cancelAction)
            }
            Button(MergeWords.primary(dialog)) { model.confirmMerge() }
                .buttonStyle(.graphite(.primary))
                .keyboardShortcut(.defaultAction)
                .disabled(refusal != nil)
                .help(refusal ?? help)
        }
        // Merge Brackets…'s bracket opened from its list: Escape goes back to the list, as Done does.
        .background {
            if dialog.kind == .brackets {
                Button("Back") { model.closeMergeRow() }
                    .keyboardShortcut(.cancelAction)
                    .opacity(0)
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            }
        }
    }

    private var help: String {
        if dialog.isEditing { return "Make the merged frame again with these frames and this base. Return." }
        if dialog.kind == .brackets { return "Back to the brackets, with these frames and this base. Return." }
        return "Merge these frames into one frame. The RAW files stay in the roll. Return."
    }
}

/// The merged frame through the roll's stock, whole: the base's picture while the planner works, a member alone while it
/// is pressed and held, the moved mask over it with Show; and a tag at its lower leading corner saying which.
private struct MergePicture: View {
    let dialog: MergeDialog
    let row: MergeRow
    let height: CGFloat?
    @Environment(RollModel.self) private var model
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let portrait = row.frames.first.map { $0.info.isPortrait } ?? false
        let held = dialog.held.flatMap { row.held[$0] }
        let image = held ?? row.picture ?? row.basePicture
        // The mockups' picture (`.pv`) has the sheet's thumbnail corner.
        let shape = RoundedRectangle(cornerRadius: Graphite.Metric.thumbnailRadius, style: .continuous)
        ZStack(alignment: .bottomLeading) {
            shape.fill(Graphite.placeholder)
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .overlay {
                        if dialog.showsMoved, held == nil, row.picture != nil, let moved = row.moved {
                            Image(decorative: moved, scale: 1)
                                .resizable()
                                .interpolation(.medium)
                                .renderingMode(.template)
                                .foregroundStyle(model.maskEditor.overlayColour.color)
                                .opacity(contrast == .increased || reduceTransparency ? MaskOverlayColour.firmOpacity : MaskOverlayColour.opacity)
                                .accessibilityHidden(true)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity)
            }
            if let tag = MergeWords.pictureTag(dialog, row: row) {
                // The mockups' tag (`.otag`): 10 by 6 points inside a 7-point corner, a half-point hairline at 0.1 white,
                // 10 points in from the picture's corner; its ground is the merged frame's pill's (`MergedFramePill`), the
                // mockups' within a few levels, and its text the pill's 0.92 white.
                Text(verbatim: tag)
                    .font(Graphite.Typeface.small)
                    .foregroundStyle(Color.white.opacity(0.92))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(MergedFramePill.ground))
                    .overlay { RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.white.opacity(0.1), lineWidth: 0.5) }
                    .padding(10)
                    .accessibilityHidden(true)
            }
        }
        .aspectRatio(height == nil ? (portrait ? 2.0 / 3.0 : 3.0 / 2.0) : nil, contentMode: .fit)
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .clipShape(shape)
        .animation(Motion.filmArrives, value: row.picture == nil)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(MergeWords.pictureTag(dialog, row: row) ?? "The merged frame")
        .accessibilityAddTraits(.isImage)
    }

}

/// The members under the picture, in capture order, each its thumbnail as the sheet shows it, its tick, its exposure over
/// the base's and its shutter time, the base's pill, Use as Base in its menu; pressed and held, it shows alone.
private struct MergeMembers: View {
    let dialog: MergeDialog
    let row: MergeRow
    @Environment(RollModel.self) private var model

    var body: some View {
        let stops = MergeWords.stops(of: row)
        GeometryReader { proxy in
            // The mockups' 10-point gap (`.members`). Three members across the card's 472 points, as the mockups draw
            // them; more get narrower, to 72 points, the narrowest at which a name and its caption still read, and scroll
            // beyond that.
            let count = CGFloat(max(1, row.frames.count)), gap: CGFloat = 10
            let width = max(72, min((proxy.size.width - gap * (count - 1)) / count, (proxy.size.width - 2 * gap) / 3))
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: gap) {
                    ForEach(row.frames, id: \.url) { frame in
                        MergeMemberTile(dialog: dialog, row: row, frame: frame, stops: stops[frame.url] ?? 0, width: width)
                    }
                }
            }
            .scrollIndicators(.never)
            .scrollBounceBehavior(.basedOnSize)
        }
        .frame(height: tileHeight)
    }

    /// The tallest tile: its 3:2 thumbnail at the widest and two lines under it, 44 points with their 3-point gaps at the
    /// label and caption fonts.
    private var tileHeight: CGFloat {
        let count = CGFloat(max(3, row.frames.count))
        let width = max(72, (472 - 10 * (count - 1)) / count)
        return width * 2 / 3 + 44
    }
}

private struct MergeMemberTile: View {
    let dialog: MergeDialog
    let row: MergeRow
    let frame: Frame
    let stops: Double
    let width: CGFloat
    @Environment(RollModel.self) private var model
    @State private var isPressing = false

    var body: some View {
        let isBase = row.base == frame.url, leftOut = row.leftOut(frame.url), isIncluded = row.isIncluded(frame.url)
        let canTick = row.plan?.holdsDecodes == true && leftOut == nil && !isBase && row.phase != .planning
        VStack(alignment: .leading, spacing: 3) {
            thumbnail
                // A frame left out shows faded. The mockups draw none; 0.45 is by eye, faint beside the ticked and still
                // plain enough to press and hold.
                .opacity(isIncluded || isBase ? 1 : 0.45)
                .overlay(alignment: .topTrailing) { tick(isIncluded: isIncluded || isBase, leftOut: leftOut, isBase: isBase, canTick: canTick) }
                .onLongPressGesture(minimumDuration: Self.hold, maximumDistance: 12) {
                } onPressingChanged: { pressing in
                    isPressing = pressing
                    holdLater(pressing)
                }
                .contextMenu {
                    Button("Use as Base") { model.useMergeBase(frame.url) }
                        .disabled(isBase || leftOut != nil || row.plan?.holdsDecodes != true)
                }
                .help(leftOut?.line ?? "Press and hold to see \(frame.name) alone")
            HStack(spacing: 6) {
                Text(verbatim: frame.name)
                    .font(Graphite.Typeface.label)
                    .foregroundStyle(Graphite.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if isBase {
                    // The mockups' pill (`.tagp`): capitals spaced 0.5, 6 by 2 points in a 5-point corner on 0.1 ink.
                    Text("BASE")
                        .font(Graphite.Typeface.pill)
                        .tracking(0.5)
                        .foregroundStyle(Graphite.secondaryText)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Graphite.ink(0.1)))
                        .fixedSize()
                }
            }
            Text(verbatim: MergeWords.memberCaption(frame, stops: stops, leftOut: leftOut != nil))
                .font(Graphite.Typeface.caption)
                .foregroundStyle(Graphite.secondaryText)
                .lineLimit(1)
        }
        .frame(width: width, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(frame.name), \(caption)\(isBase ? ", base" : "")\(leftOut.map { ", \($0.line)" } ?? (isIncluded || isBase ? "" : ", left out"))")
        .accessibilityAddTraits(isIncluded ? .isSelected : [])
        .accessibilityAction(named: isIncluded ? "Leave out" : "Take in") { if canTick { model.toggleMergeMember(frame.url) } }
        .accessibilityAction(named: "Use as Base") { model.useMergeBase(frame.url) }
    }

    /// The member at its own exposure through the base's look, from the plan's decode (`MergeRow.held`), so a darker
    /// frame shows darker, as the mockups draw them; until it is made, the sheet's thumbnail of a frame of the roll, and for
    /// Edit Merge's members, which are no frames of the roll, the bed.
    @ViewBuilder private var thumbnail: some View {
        let shape = RoundedRectangle(cornerRadius: Graphite.Metric.thumbnailRadius, style: .continuous)
        if let picture = row.held[frame.url] {
            ZStack {
                shape.fill(Graphite.placeholder)
                Image(decorative: picture, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
            }
            .frame(width: width, height: width * 2 / 3)
            .clipShape(shape)
        } else if let sheetFrame = model.roll?.frames.first(where: { $0.url == frame.url }) {
            FrameCell(frame: sheetFrame, width: width, stock: model.stockIndex(for: sheetFrame), priority: .high, showsBed: false)
        } else {
            shape.fill(Graphite.placeholder)
                .frame(width: width, height: width * 2 / 3)
        }
    }

    private var caption: String { MergeWords.memberCaption(frame, stops: stops, leftOut: false) }

    /// How long a press is held before the member shows alone: a quarter second, by hand, longer than a click takes and
    /// short enough to read as the press itself. A press that moves 12 points, by hand too, is no hold.
    static let hold: TimeInterval = 0.25

    /// A press shows the member alone once it has been held, as the long press's own moment says; a click on the tick is not
    /// one.
    private func holdLater(_ pressing: Bool) {
        guard pressing else {
            if dialog.held == frame.url { model.holdMergeMember(nil) }
            return
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(Self.hold))
            if isPressing { model.holdMergeMember(frame.url) }
        }
    }

    @ViewBuilder private func tick(isIncluded: Bool, leftOut: MergePlanner.LeftOut?, isBase: Bool, canTick: Bool) -> some View {
        Button {
            if canTick { model.toggleMergeMember(frame.url) }
        } label: {
            ZStack {
                // The mockups' tick (`.tick`) is 18 points, its check 10; the symbols at 9 and 10 points draw about that.
                // The ticked circle is near white over the picture and its check near black; the unticked a ring of 0.9
                // white over 0.25 black, by eye, so it reads on sky and on shadow.
                if leftOut != nil {
                    Circle().fill(MergedFramePill.ground)
                    Image(systemName: "exclamationmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Color.white.opacity(0.92))
                } else if isIncluded {
                    Circle().fill(Color.white.opacity(0.94))
                    Image(systemName: "checkmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Color.black.opacity(0.8))
                } else {
                    Circle().fill(Color.black.opacity(0.25))
                    Circle().strokeBorder(Color.white.opacity(0.9), lineWidth: 1.5)
                }
            }
            // The mockups' tick: 18 points, 5 in from the tile's corner, its shadow 0.35 black half a point down.
            .frame(width: 18, height: 18)
            .shadow(color: .black.opacity(0.35), radius: 1, y: 0.5)
            .padding(5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The base's tick is drawn as the others are, as the mockups draw it, and does nothing.
        .disabled(!canTick && !isBase)
        .help(leftOut?.line ?? (isBase ? "The base is always in the merge" : isIncluded ? "Leave \(frame.name) out" : "Take \(frame.name) in"))
        .accessibilityHidden(true)
    }
}

/// One status line, no settings: how the frames line up, with Show for what moved; the planner's refusal in its place,
/// which disables Merge; and while it works, "Lining up 3 frames…".
private struct MergeStatusLine: View {
    let dialog: MergeDialog
    let row: MergeRow
    @Environment(RollModel.self) private var model

    var body: some View {
        // The mockups' status line (`.status`): 8 between its icon and its words, the icon 15 points at a hairline weight,
        // which a 13-point light symbol in a 16-point column draws.
        HStack(spacing: 8) {
            Group {
                if row.phase == .planning || (row.phase == .replanning && row.refusal == nil) {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: 13, weight: .light))
                        .foregroundStyle(Graphite.secondaryText)
                }
            }
            .frame(width: 16)
            .accessibilityHidden(true)
            Text(verbatim: MergeWords.status(dialog, row: row))
                .font(Graphite.Typeface.label)
                .foregroundStyle(row.refusal == nil ? Graphite.secondaryText : Graphite.text)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if row.refusal == nil, case .moved = row.plan?.status, row.moved != nil {
                Button(dialog.showsMoved ? "Hide" : "Show") { model.showMergeMovement(!dialog.showsMoved) }
                    .buttonStyle(.graphite(.secondary, size: .small))
                    .help(dialog.showsMoved ? "Hide what moved" : "Show where something moved between the frames, in the mask overlay’s colour")
            }
        }
        // The small Show button's height, so the line does not jump when Show comes and goes.
        .frame(minHeight: 24)
        .accessibilityElement(children: .combine)
    }

    private var symbol: String {
        if row.refusal != nil { return "exclamationmark.triangle" }
        switch row.plan?.status {
        case .moved: return "circle.dashed"
        default: return "checkmark.circle"
        }
    }
}

// MARK: - Several brackets

/// Every bracket at once (the mockups' figure 05): a row each, its frames, how far apart and how they line up, a tick;
/// one refused says why and starts unticked. A click on a row opens it as one bracket.
private struct MergeBracketsList: View {
    let dialog: MergeDialog
    @Environment(RollModel.self) private var model

    var body: some View {
        let refusal = model.mergeConfirmRefusal
        VStack(alignment: .leading, spacing: 0) {
            Text("Merge brackets")
                .font(Graphite.Typeface.panelTitle)
                .foregroundStyle(Graphite.text)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: MergeWords.listSubtitle(dialog, model: model))
                .font(Graphite.Typeface.body)
                .foregroundStyle(Graphite.secondaryText)
                .lineLimit(1)
                .truncationMode(.middle)
                // The mockups' figure 05: 6 under the title, 22 to the section label spaced 1.2, 8 under it.
                .padding(.top, 6)
                .padding(.bottom, 22)
            Text("FOUND IN THIS ROLL")
                .font(Graphite.Typeface.pageSection)
                .tracking(1.2)
                .foregroundStyle(Graphite.tertiaryText)
                .padding(.bottom, 8)
                .accessibilityAddTraits(.isHeader)
            // Rows 6 points apart (`.rows`). The list scrolls past 360 points, about five rows, by hand, so a roll of many
            // brackets keeps the card inside a small window.
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(dialog.rows) { row in
                        MergeBracketRow(dialog: dialog, row: row)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 360)
            .fixedSize(horizontal: false, vertical: true)
            if let line = MergeWords.listStatus(dialog) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).frame(width: 16)
                    Text(verbatim: line)
                        .font(Graphite.Typeface.label)
                        .foregroundStyle(Graphite.secondaryText)
                }
                .padding(.top, 12)
                .accessibilityElement(children: .combine)
            }
            SectionDivider()
                .padding(.top, 14)
            HStack(spacing: Graphite.Metric.s) {
                Text(verbatim: MergeWords.footnote(dialog, model: model))
                    .font(Graphite.Typeface.small)
                    .foregroundStyle(Graphite.tertiaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Cancel") { model.endMerge() }
                    .buttonStyle(.graphite(.secondary))
                    .keyboardShortcut(.cancelAction)
                Button(MergeWords.primary(dialog)) { model.confirmMerge() }
                    .buttonStyle(.graphite(.primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(refusal != nil)
                    .help(refusal ?? "Merge each bracket ticked into one frame. The RAW files stay in the roll. Return.")
            }
            .padding(.top, 18)
        }
    }
}

private struct MergeBracketRow: View {
    let dialog: MergeDialog
    let row: MergeRow
    @Environment(RollModel.self) private var model
    @State private var isHovered = false

    var body: some View {
        let index = dialog.rows.firstIndex { $0.id == row.id } ?? 0
        let canOpen = row.phase == .planned && row.plan != nil
        // The mockups' row (`.row`): 13 between its parts.
        HStack(spacing: 13) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: MergeWords.range(row.frames))
                    .font(Graphite.Typeface.label.weight(.medium))
                    .foregroundStyle(Graphite.text)
                    .lineLimit(1)
                Text(verbatim: MergeWords.rowDetail(row))
                    .font(Graphite.Typeface.small)
                    .foregroundStyle(row.refusal == nil ? Graphite.secondaryText : Graphite.text)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // The mockups' strip (`.strip`): 44-point thumbnails 3 apart; five at most, by hand, so the row's words keep room.
            HStack(spacing: 3) {
                ForEach(row.frames.prefix(5), id: \.url) { frame in
                    let shown = model.roll?.frames.first { $0.url == frame.url } ?? frame
                    FrameCell(frame: shown, width: 44, stock: model.stockIndex(for: shown), priority: .low, showsBed: false)
                        .opacity(row.isLeftOut(frame.url) ? 0.45 : 1)
                }
            }
            .accessibilityHidden(true)
            Button {
                model.tickMergeRow(index, !row.isTicked)
            } label: {
                ZStack {
                    if row.isTicked {
                        Circle().fill(Color.white.opacity(0.94))
                        // The mockups' row tick (`.chk`), the member's: 18 points, its check 10.
                        Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Color.black.opacity(0.8))
                    } else {
                        Circle().strokeBorder(Graphite.ink(0.5), lineWidth: 1.5)
                    }
                }
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!row.canMerge)
            .help(row.refusal ?? (row.isTicked ? "Leave this bracket as it is" : "Merge this bracket"))
            .accessibilityLabel(MergeWords.range(row.frames))
            .accessibilityValue(row.isTicked ? "ticked" : "not ticked")
        }
        // The mockups' row: 12 by 10 points inside an 11-point corner on 0.07 ink with a half-point hairline; hovered, 0.03
        // more, by hand, to say a click opens it.
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Graphite.ink(isHovered && canOpen ? 0.1 : 0.07)))
        .overlay { RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Graphite.hairline, lineWidth: 0.5) }
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture { if canOpen { model.openMergeRow(index) } }
        .help(canOpen ? "Open this bracket to choose its frames and its base" : row.refusal ?? "")
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Open") { if canOpen { model.openMergeRow(index) } }
    }

}

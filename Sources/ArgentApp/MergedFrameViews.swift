import ArgentRoll
import SwiftUI

// The merged frame and the roll's brackets as the roll's views draw them (docs/bracket-merge-plan.md, 4.1 and 4.3): the
// sheet's square brackets and pill, the filmstrip's tile, and the Adjust head's line.

/// A square bracket beside a well, the mark a photographer draws round a run of frames on a contact sheet
/// (docs/bracket-merge-plan.md, 4.1): an upright at the leading edge of a bracket's first well, its ends turned in toward the
/// well, and the same at the trailing edge of its last; both round a merged frame. Drawn in the well's own space, outside it,
/// so a bracket that wraps a row keeps a mark at each end, and nothing is drawn on the photographs.
struct SheetBracketShape: Shape {
    var leading: Bool
    var trailing: Bool

    /// The plan's 1 pt.
    static let lineWidth: CGFloat = 1
    /// How far the upright's centre stands out from the well: clear of the selection ring, whose outer edge is 3 pt out
    /// (`WellOutline`), by a point; and in the sheet's 12 pt gutter, two brackets back to back keep 2 pt between their
    /// uprights rather than running into one line.
    static let outset: CGFloat = 4.5
    /// How far the ends reach past the well's top and bottom: beyond the ring's 3 pt, clear of it, and inside the 6 pt
    /// gap to the file name.
    static let reach: CGFloat = 5
    /// The turned-in ends' length, to the ring's outer edge but not over the well.
    static let end: CGFloat = 3.5

    func path(in rect: CGRect) -> Path {
        var path = Path()
        func bracket(at x: CGFloat, inward: CGFloat) {
            path.move(to: CGPoint(x: x + inward * Self.end, y: rect.minY - Self.reach))
            path.addLine(to: CGPoint(x: x, y: rect.minY - Self.reach))
            path.addLine(to: CGPoint(x: x, y: rect.maxY + Self.reach))
            path.addLine(to: CGPoint(x: x + inward * Self.end, y: rect.maxY + Self.reach))
        }
        if leading { bracket(at: rect.minX - Self.outset, inward: 1) }
        if trailing { bracket(at: rect.maxX + Self.outset, inward: -1) }
        return path
    }
}

/// A merged frame's pill at its well's lower leading corner (docs/bracket-merge-plan.md, 4.3): the stacked-frames symbol
/// and how many frames it holds, on a dark drop that reads on a bright sky as on a night scene, as the mockups draw it.
struct MergedFramePill: View {
    let count: Int

    /// From the well's lower leading corner, the mockups' 6 pt.
    static let inset: CGFloat = 6
    /// The mockups' graphite, #2f3133, which the pill's ground and the filmstrip's tile are.
    static let graphite = Color(red: 47 / 255, green: 49 / 255, blue: 51 / 255)
    /// The mockups' ground: the graphite at 80 %, with a hairline of white at 18 % round it.
    static let ground = graphite.opacity(0.8)

    var body: some View {
        // The mockups' 6 pt corner, 3 pt between symbol and count, an 11 pt medium count and its symbol a point smaller.
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        HStack(spacing: 3) {
            Image(systemName: "rectangle.stack")
                .font(.system(size: 10, weight: .medium))
            Text(verbatim: "\(count)")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
        }
        .foregroundStyle(Color.white.opacity(0.92))
        // The mockups' 3, 7, 3 and 6 pt.
        .padding(.leading, 6)
        .padding(.trailing, 7)
        .padding(.vertical, 3)
        .background(shape.fill(Self.ground))
        .overlay { shape.strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5) }
        .help("A merged frame of \(count) frames")
        .accessibilityHidden(true)
    }
}

/// A merged frame's mark on its filmstrip thumbnail: the stacked-frames symbol on a dark tile, the plan's 9 pt.
struct MergedFrameTile: View {
    /// The plan's 9 pt (docs/bracket-merge-plan.md, 4.3).
    static let side: CGFloat = 9

    var body: some View {
        Image(systemName: "rectangle.stack")
            // 6 pt bold leaves about a point and a half of tile round the symbol, and rendered at 2x its stacked edges
            // still read apart (an offscreen render beside the mockups' tile).
            .font(.system(size: 6, weight: .bold))
            .foregroundStyle(Color.white.opacity(0.92))
            .frame(width: Self.side, height: Self.side)
            // The mockups' tile: graphite at 88 % with a 2.5 pt corner.
            .background(RoundedRectangle(cornerRadius: 2.5, style: .continuous).fill(MergedFramePill.graphite.opacity(0.88)))
            .help("A merged frame")
            .accessibilityHidden(true)
    }
}

/// The Adjust head's line for a merged frame, under "Starting from" (docs/bracket-merge-plan.md, 4.3): "Merged from" and a
/// chip, "3 frames", whose menu lists the frames it holds with their exposures, the base marked, then Edit Merge… and
/// Separate Frames. Nothing on another frame, so Adjust is as it was.
struct AdjustMergedFrom: View {
    let frame: Frame
    @Environment(RollModel.self) private var model

    var body: some View {
        if let merge = frame.merge {
            // "3 frames"; "2 of 3 frames" when one it holds was left out of the merge, as the dialog's picture says it.
            let taken = merge.document.members.filter(\.isIncluded).count, held = merge.members.count
            let count = taken == held ? RollModel.framesText(held) : "\(taken) of \(RollModel.framesText(held))"
            HStack(spacing: 5) {
                Text("Merged from")
                    .font(Graphite.Typeface.small)
                    .foregroundStyle(Graphite.secondaryText)
                    .lineLimit(1)
                    .accessibilityHidden(true)
                Menu {
                    MenuEntries(make: { MergeMenu.members(of: frame, model: model) })
                } label: {
                    InspectorChipFace(text: count)
                }
                .graphiteMenu()
                .help("The frames this merged frame was made from")
                .accessibilityLabel("Merged from")
                .accessibilityValue(count)
            }
            .frame(height: 20)
        }
    }
}

/// The menus of a merged frame's own line (`AdjustMergedFrom`), as tables (`MenuEntry`) made when the menu opens.
@MainActor enum MergeMenu {
    /// Each frame the merged frame holds, in capture order, by name with its exposure over the base's and its shutter time,
    /// the base marked and a tick on each the merge takes in; each opens Edit Merge…, where that is changed. Then the
    /// merged frame's own rows (`FrameMenu.merged`).
    static func members(of frame: Frame, model: RollModel) -> [MenuEntry] {
        guard let merge = frame.merge else { return [] }
        let refusal = model.editMergeRefusal(frame)
        let rows = RollModel.memberRows(of: merge).map { row in
            MenuEntry.action(row.id, row.title, isEnabled: refusal == nil, isOn: row.isIncluded,
                             help: refusal ?? "Change which frames the merge takes in") { model.beginEditMerge(frame) }
        }
        return MenuEntry.sections([rows, FrameMenu.merged(frame, model: model)])
    }
}

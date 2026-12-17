import ArgentRoll
import SwiftUI

struct SheetBracketShape: Shape {
    var leading: Bool
    var trailing: Bool

    static let lineWidth: CGFloat = 1
    static let outset: CGFloat = 4.5
    static let reach: CGFloat = 5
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

struct MergedFramePill: View {
    let count: Int

    static let inset: CGFloat = 6
    static let graphite = Color(red: 47 / 255, green: 49 / 255, blue: 51 / 255)
    static let ground = graphite.opacity(0.8)

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        HStack(spacing: 3) {
            Image(systemName: "rectangle.stack")
                .font(.system(size: 10, weight: .medium))
            Text(verbatim: "\(count)")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
        }
        .foregroundStyle(Color.white.opacity(0.92))
        .padding(.leading, 6)
        .padding(.trailing, 7)
        .padding(.vertical, 3)
        .background(shape.fill(Self.ground))
        .overlay { shape.strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5) }
        .help("A merged frame of \(count) frames")
        .accessibilityHidden(true)
    }
}

struct MergedFrameTile: View {
    static let side: CGFloat = 9

    var body: some View {
        Image(systemName: "rectangle.stack")
            .font(.system(size: 6, weight: .bold))
            .foregroundStyle(Color.white.opacity(0.92))
            .frame(width: Self.side, height: Self.side)
            .background(RoundedRectangle(cornerRadius: 2.5, style: .continuous).fill(MergedFramePill.graphite.opacity(0.88)))
            .help("A merged frame")
            .accessibilityHidden(true)
    }
}

struct AdjustMergedFrom: View {
    let frame: Frame
    @Environment(RollModel.self) private var model

    var body: some View {
        if let merge = frame.merge {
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

@MainActor enum MergeMenu {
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

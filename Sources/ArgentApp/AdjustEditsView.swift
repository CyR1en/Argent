import ArgentCore
import ArgentRoll
import SwiftUI

struct AdjustEditsView: View {
    let frame: Frame
    @Environment(RollModel.self) private var model

    var body: some View {
        let edits = model.inspectorEdits(for: frame), canAdjust = model.canAdjust(frame)
        let groups = AdjustInspectorTab.allCases.compactMap { tab -> (tab: AdjustInspectorTab, lines: [InspectorEdits.Line])? in
            let lines = model.inspectorEditLines(in: tab, of: edits, for: frame)
            return lines.isEmpty ? nil : (tab, lines)
        }
        if groups.isEmpty {
            Text(verbatim: Self.empty(from: model.startingPoint(for: frame)))
                .font(Graphite.Typeface.label)
                .foregroundStyle(Graphite.secondaryText)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(groups.enumerated()), id: \.element.tab) { index, group in
                    EditsHeading(tab: group.tab) { model.openInspectorSection(group.tab, for: frame) }
                        .padding(.top, index == 0 ? 0 : Graphite.Metric.l)
                        .padding(.bottom, 3)
                    ForEach(group.lines) { line in
                        EditsLine(line: line, focus: group.tab.title, canClear: canAdjust,
                                  open: { model.revealInspectorEdit(InspectorDestination(line.item)) },
                                  clear: { model.clearInspectorEdit(line.item, for: frame) })
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Edits on this frame")
        }
    }

    static func empty(from origin: AutomaticBaseline.Origin) -> String {
        "No edits on this frame.\nIt shows \(origin == .original ? "the Original" : "Auto") as it is."
    }
}

private struct EditsHeading: View {
    let tab: AdjustInspectorTab
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: tab.symbol)
                    .font(.system(size: 11, weight: .light))
                    .frame(width: 13)
                    .accessibilityHidden(true)
                Text(verbatim: tab.title)
                    .font(Graphite.Typeface.small)
                    .lineLimit(1)
            }
            .padding(.leading, 4)
            .padding(.trailing, 7)
            .frame(height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(InspectorQuietStyle(radius: Graphite.Metric.segmentRadius))
        .padding(.leading, -4)
        .help("Open \(tab.title)")
        .accessibilityLabel(tab.title)
        .accessibilityHint("Opens \(tab.title).")
        .accessibilityAddTraits(.isHeader)
    }
}

private struct EditsLine: View {
    let line: InspectorEdits.Line
    let focus: String
    let canClear: Bool
    let open: () -> Void
    let clear: () -> Void
    @State private var isHovered = false
    @FocusState private var clearFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let bleed: CGFloat = 7
    static let height: CGFloat = 27
    static let nameWidth: CGFloat = Graphite.Metric.adjustColumn * 0.6

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        HStack(spacing: 4) {
            Button(action: open) {
                Text(verbatim: line.title)
                    .font(Graphite.Typeface.label)
                    .foregroundStyle(Graphite.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: Self.nameWidth, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
                    .contentShape(Rectangle())
            }
            .buttonStyle(MaskPressStyle())
            .accessibilityLabel(line.title)
            .accessibilityValue(line.value)
            .accessibilityHint("Opens this edit in \(focus).")
            Button(action: clear) {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 9, weight: .medium))
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(InspectorQuietStyle(radius: 4))
            .focused($clearFocused)
            .disabled(!canClear)
            .opacity(canClear && (isHovered || clearFocused) ? 1 : 0)
            .help("Clear \(line.title)")
            .accessibilityLabel("Clear \(line.title)")
            Spacer(minLength: Graphite.Metric.xs)
            Text(verbatim: line.value)
                .font(Graphite.Typeface.small.monospacedDigit())
                .foregroundStyle(Graphite.secondaryText)
                .lineLimit(1)
                .truncationMode(.tail)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, Self.bleed)
        .frame(height: Self.height)
        .background(shape.fill(Graphite.ink(isHovered ? 0.06 : 0)))
        .contentShape(shape)
        .onTapGesture(perform: open)
        .padding(.horizontal, -Self.bleed)
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isHovered)
        .help("\(line.title) · \(line.value). Click to open it in \(focus).")
    }
}

import ArgentCore
import ArgentRoll
import SwiftUI

/// Edits, the page of the spine's last item: everything the frame holds of its own, a line each under the focus it belongs
/// to, the focuses in the spine's order. A line is the edit's name and where it stands; a click on it opens its focus on
/// that control, which answers once (`RevealedEdit`), and the arrow beside its name, there while the pointer is on the line,
/// clears that one edit. A focus's name over its lines opens the focus.
///
/// It is for reading and for going, and nothing is changed in it but by clearing: until 2026-12-07 the panel's Edited
/// filter drew the moved sliders themselves here, a second place to drag each from, with the photograph's tools a tab away.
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

    /// What the page says of a frame with nothing of its own.
    static func empty(from origin: AutomaticBaseline.Origin) -> String {
        "No edits on this frame.\nIt shows \(origin == .original ? "the Original" : "Auto") as it is."
    }
}

/// A focus's name over its lines, with its symbol: a button that opens the focus.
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
        // Its symbol stands where the lines' names begin: the face's own padding is outside the column.
        .padding(.leading, -4)
        .help("Open \(tab.title)")
        .accessibilityLabel(tab.title)
        .accessibilityHint("Opens \(tab.title).")
        .accessibilityAddTraits(.isHeader)
    }
}

/// One line of Edits: the edit's name, the arrow that clears it, and its value at the column's trailing edge. The whole
/// line answers a click by opening the edit where it is made; its name is the button a keyboard and VoiceOver press.
private struct EditsLine: View {
    let line: InspectorEdits.Line
    /// The name of the focus it opens in.
    let focus: String
    let canClear: Bool
    let open: () -> Void
    let clear: () -> Void
    @State private var isHovered = false
    @FocusState private var clearFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// How far the line's fill runs past the column each side, so its words stay on the column's edges.
    static let bleed: CGFloat = 7
    static let height: CGFloat = 27
    /// The most a name takes of the line, which leaves its value the rest.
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

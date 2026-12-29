import ArgentCore
import ArgentRoll
import SwiftUI

struct AdjustSpine: View {
    let frame: Frame
    @Environment(RollModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var selection

    static let itemHeight: CGFloat = 50
    static let lens = CGSize(width: 32, height: 28)
    static let lensInset: CGFloat = 6

    var body: some View {
        let here = model.inspectorNavigation.page
        let held = model.inspectorEdits(of: model.manualAdjustments(for: frame), for: frame)
        GlassEffectContainer(spacing: 0) {
            VStack(spacing: 0) {
                ForEach(Array(AdjustInspectorTab.groups.enumerated()), id: \.offset) { index, group in
                    if index > 0 { separator }
                    ForEach(group, id: \.self) { tab in
                        item(.focus(tab), title: tab.title, symbol: tab.symbol, label: tab.accessibilityLabel, value: held.summary(for: tab),
                             help: tab.help, isSelected: here == .focus(tab)) {
                            model.openInspectorSection(tab, for: frame)
                        }
                    }
                }
                Spacer(minLength: 0)
                item(.edits, title: AdjustInspectorPage.edits.title, symbol: AdjustInspectorPage.editsSymbol, label: "Edits on this frame",
                     value: held.count == 0 ? "No edits" : InspectorEdits.editCount(held.count), help: AdjustInspectorPage.editsHelp,
                     isSelected: here == .edits) {
                    model.openInspectorEdits(for: frame)
                }
                .frame(height: Graphite.Metric.adjustFoot, alignment: .bottom)
                .frame(maxWidth: .infinity)
                .overlay(alignment: .top) { Graphite.ink(0.08).frame(height: 1).accessibilityHidden(true) }
            }
        }
        .animation(reduceMotion ? nil : Graphite.Motion.surface, value: here)
        .padding(.top, Self.lensInset)
        .hoverGlide(axis: .vertical, ink: 0.055, pressScale: 0.9)
        .frame(width: Graphite.Metric.adjustSpine)
        .frame(maxHeight: .infinity)
        .background(Color.black.opacity(Graphite.isDark ? 0.15 : 0.05))
        .overlay(alignment: .trailing) { Graphite.ink(0.07).frame(width: 1).accessibilityHidden(true) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Adjustment focus")
    }

    private var separator: some View {
        Graphite.ink(0.1)
            .frame(width: 18, height: 1)
            .padding(.bottom, 9)
            .accessibilityHidden(true)
    }

    private func item(_ page: AdjustInspectorPage, title: String, symbol: String, label: String, value: String, help: String,
                      isSelected: Bool, action: @escaping () -> Void) -> some View {
        SpineItem(frame: frame, page: page, title: title, symbol: symbol, isSelected: isSelected, selection: selection, action: action)
            .help(help)
            .accessibilityLabel(label)
            .accessibilityValue(value)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct SpineItem: View {
    let frame: Frame
    let page: AdjustInspectorPage
    let title: String
    let symbol: String
    let isSelected: Bool
    let selection: Namespace.ID
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: symbol)
                    .font(.system(size: 15, weight: isSelected ? .medium : .regular))
                    .foregroundStyle(isSelected ? Graphite.selection : isHovered ? Graphite.text : Graphite.secondaryText)
                    .frame(width: AdjustSpine.lens.width, height: AdjustSpine.lens.height)
                    .glassSelection(isSelected, in: selection)
                    .overlay(alignment: .topTrailing) {
                        if case .focus(let tab) = page { SpineDot(frame: frame, tab: tab) }
                    }
                Text(verbatim: title)
                    .font(.system(size: 10, weight: isSelected ? .medium : .regular))
                    .kerning(0.1)
                    .lineLimit(1)
                    .fixedSize()
                    .frame(height: 10)
            }
            .foregroundStyle(isSelected || isHovered ? Graphite.text : Graphite.secondaryText)
            .frame(width: Graphite.Metric.adjustSpine, height: AdjustSpine.itemHeight, alignment: .top)
            .contentShape(Rectangle())
        }
        .buttonStyle(SpineItemStyle(isJoined: !isSelected))
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isHovered)
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isSelected)
    }
}

private struct SpineDot: View {
    let frame: Frame
    let tab: AdjustInspectorTab
    @Environment(RollModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let holds = model.inspectorEdits(for: frame).count(in: tab) > 0
        ZStack {
            if holds {
                Circle()
                    .fill(Graphite.selection)
                    .frame(width: 4, height: 4)
                    .transition(.lands)
            }
        }
        .frame(width: 4, height: 4)
        .padding(.top, 4)
        .padding(.trailing, 11 - (Graphite.Metric.adjustSpine - AdjustSpine.lens.width) / 2)
        .animation(reduceMotion ? nil : Graphite.Motion.land, value: holds)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct SpineItemStyle: ButtonStyle {
    let isJoined: Bool

    func makeBody(configuration: Configuration) -> some View {
        let side = (Graphite.Metric.adjustSpine - AdjustSpine.lens.width) / 2
        configuration.label
            .joinsHoverGlide(radius: AdjustSpine.lens.height / 2, isPressed: configuration.isPressed, isJoined: isJoined,
                             inset: EdgeInsets(top: 0, leading: side, bottom: AdjustSpine.itemHeight - AdjustSpine.lens.height, trailing: side))
    }
}

import ArgentCore
import ArgentRoll
import SwiftUI

/// The spine's own coordinate space, in which its items say where they are.
private let adjustSpineSpace = "adjustSpine"

/// The Adjust panel's spine: the focuses down its leading edge, a symbol over its word each, in three groups, with Edits at
/// its foot, level with the panel's own foot. A click opens that focus's page beside it, and there is always one open: the
/// panel shows one kind of work at a time, where it used to stack six sections under one another.
///
/// Where you are has one lens behind its symbol, which goes from one focus to the next as a drop does (`Drop`), longer and
/// a little thinner on the way. It is drawn, not glass: the panel is a solid surface, and nothing in it is glass. It stands
/// 6 points in from the panel's top and side, 10 round inside the panel's 16, so the two corners share a centre. The light
/// fill under the pointer is one too, going from item to item (`HoverGlide`), and a focus that holds something of the
/// frame's own has a dot at its symbol's corner.
struct AdjustSpine: View {
    let frame: Frame
    @Environment(RollModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Where each item's symbol is in the spine, for the lens.
    @State private var places: [AdjustInspectorPage: CGRect] = [:]
    /// The item the pointer holds down.
    @State private var pressed: AdjustInspectorPage?

    /// An item: as wide as the spine, its symbol's box at its top and its word under it.
    static let itemHeight: CGFloat = 50
    /// The lens, and the box an item's symbol is centred in.
    static let lens = CGSize(width: 32, height: 28)
    static let lensRadius: CGFloat = 10
    /// From the panel's top and its side to the lens: the panel's radius less the lens's.
    static let lensInset: CGFloat = Graphite.Metric.workspaceRadius - lensRadius

    var body: some View {
        let here = model.inspectorNavigation.page
        // What VoiceOver says each focus holds, from the edit and not the print: said as a gesture ends, not at its every step.
        let held = model.inspectorEdits(of: model.manualAdjustments(for: frame), for: frame)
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
        .padding(.top, Self.lensInset)
        // Over the hover's fill and under the items: the lens of where you are.
        .background(alignment: .topLeading) {
            if let place = places[here] { lens(on: here, at: place) }
        }
        .hoverGlide(axis: .vertical, ink: 0.055, depth: 0.9)
        .coordinateSpace(.named(adjustSpineSpace))
        .frame(width: Graphite.Metric.adjustSpine)
        .frame(maxHeight: .infinity)
        // A shade under the panel, and a hairline between it and the page.
        .background(Color.black.opacity(Graphite.isDark ? 0.15 : 0.05))
        .overlay(alignment: .trailing) { Graphite.ink(0.07).frame(width: 1).accessibilityHidden(true) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Adjustment focus")
    }

    /// A hairline between two groups.
    private var separator: some View {
        Graphite.ink(0.1)
            .frame(width: 18, height: 1)
            .padding(.bottom, 9)
            .accessibilityHidden(true)
    }

    private func item(_ page: AdjustInspectorPage, title: String, symbol: String, label: String, value: String, help: String,
                      isSelected: Bool, action: @escaping () -> Void) -> some View {
        SpineItem(frame: frame, page: page, title: title, symbol: symbol, isSelected: isSelected, pressed: { isDown in
            if isDown { pressed = page } else if pressed == page { pressed = nil }
        }, place: { places[page] = $0 }, action: action)
            .help(help)
            .accessibilityLabel(label)
            .accessibilityValue(value)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// The lens of where you are, behind the symbol at `place`.
    private func lens(on page: AdjustInspectorPage, at place: CGRect) -> some View {
        let isPressed = pressed == page && !reduceMotion
        return Drop(id: page, span: Span(start: place.minY, end: place.maxY)) { span in
            SpineLens()
                .frame(width: place.width * (1 - 0.14 * span.stretch(from: place.height)), height: max(0, span.length))
                .scaleEffect(isPressed ? 0.9 : 1)
                .animation(reduceMotion ? nil : (isPressed ? Graphite.Motion.press : Graphite.Motion.release), value: isPressed)
                .frame(width: place.width)
                .offset(x: place.minX, y: span.start)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The spine's lens: a pane a shade lighter than the panel, with a fine rim and a little shadow under it. Drawn, since the
/// panel it lies on is solid and no glass is laid on it.
private struct SpineLens: View {
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: AdjustSpine.lensRadius, style: .continuous)
        let isDark = Graphite.isDark
        shape.fill(Color.white.opacity(isDark ? 0.11 : 0.62))
            .overlay {
                shape.strokeBorder(contrast == .increased ? Graphite.strongBorder : isDark ? Color.white.opacity(0.15) : Color.black.opacity(0.08),
                                   lineWidth: contrast == .increased ? 1 : 0.5)
            }
            .shadow(color: Color.black.opacity(0.16), radius: 2, y: 1)
    }
}

/// One of the spine's items: a fine line symbol in the lens's box, and its word under it. The lens and the fill under the
/// pointer are the spine's; the item's own are its dot and its dip under a press.
private struct SpineItem: View {
    let frame: Frame
    let page: AdjustInspectorPage
    let title: String
    let symbol: String
    let isSelected: Bool
    /// The pointer went down on the item, or let it go.
    let pressed: (Bool) -> Void
    /// Where the symbol's box is in the spine.
    let place: (CGRect) -> Void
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
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(adjustSpineSpace)) } action: { place($0) }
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
        .buttonStyle(SpineItemStyle(isJoined: !isSelected, pressed: pressed))
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isHovered)
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isSelected)
    }
}

/// The dot at a focus's corner: the frame holds something of its own there. Apart from its item, since it follows the print
/// through a slider's drag (`RollModel.inspectorEdits`) and the item need not.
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
        // 4 points down from the item's top, and 11 in from its side: at the corner of the lens.
        .padding(.top, 4)
        .padding(.trailing, 11 - (Graphite.Metric.adjustSpine - AdjustSpine.lens.width) / 2)
        .animation(reduceMotion ? nil : Graphite.Motion.land, value: holds)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// A spine item under the pointer's press: its symbol and its word dip, and come back up past their rest.
private struct SpineItemStyle: ButtonStyle {
    /// Whether the spine's hover fill comes to it; not to the focus that is open, which has the lens.
    let isJoined: Bool
    let pressed: (Bool) -> Void

    func makeBody(configuration: Configuration) -> some View {
        Pressable(configuration: configuration, style: self)
    }

    private struct Pressable: View {
        let configuration: ButtonStyle.Configuration
        let style: SpineItemStyle

        var body: some View {
            let side = (Graphite.Metric.adjustSpine - AdjustSpine.lens.width) / 2
            configuration.label
                .pressSpring(configuration.isPressed, depth: 0.94)
                .joinsHoverGlide(radius: AdjustSpine.lensRadius, isPressed: configuration.isPressed, isJoined: style.isJoined,
                                 inset: EdgeInsets(top: 0, leading: side, bottom: AdjustSpine.itemHeight - AdjustSpine.lens.height, trailing: side))
                .onChange(of: configuration.isPressed) { _, isDown in style.pressed(isDown) }
        }
    }
}

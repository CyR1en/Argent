import ArgentCore
import ArgentRoll
import SwiftUI

private let adjustSpineSpace = "adjustSpine"

struct AdjustSpine: View {
    let frame: Frame
    @Environment(RollModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var places: [AdjustInspectorPage: CGRect] = [:]
    @State private var pressed: AdjustInspectorPage?

    static let itemHeight: CGFloat = 50
    static let lens = CGSize(width: 32, height: 28)
    static let lensRadius: CGFloat = 10
    static let lensInset: CGFloat = Graphite.Metric.workspaceRadius - lensRadius

    var body: some View {
        let here = model.inspectorNavigation.page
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
        .background(alignment: .topLeading) {
            if let place = places[here] { lens(on: here, at: place) }
        }
        .hoverGlide(axis: .vertical, ink: 0.055, depth: 0.9)
        .coordinateSpace(.named(adjustSpineSpace))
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
        SpineItem(frame: frame, page: page, title: title, symbol: symbol, isSelected: isSelected, pressed: { isDown in
            if isDown { pressed = page } else if pressed == page { pressed = nil }
        }, place: { places[page] = $0 }, action: action)
            .help(help)
            .accessibilityLabel(label)
            .accessibilityValue(value)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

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

private struct SpineItem: View {
    let frame: Frame
    let page: AdjustInspectorPage
    let title: String
    let symbol: String
    let isSelected: Bool
    let pressed: (Bool) -> Void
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

import AppKit
import SwiftUI

extension View {
    func glassSelection(_ selected: Bool, in namespace: Namespace.ID, shape: some Shape = .capsule) -> some View {
        glassEffect(selected ? .regular.interactive() : .identity, in: shape)
            .glassEffectID(selected ? "selection" : nil, in: namespace)
    }

    func glassPickerBackground() -> some View {
        background { Color.clear.glassEffect(.regular, in: .capsule).allowsHitTesting(false) }
    }
}

/// AppKit keeps icon-only segments, combined labels and an empty selection in one native control.
struct GraphiteSegmented<Value: Hashable>: View {
    struct Segment: Equatable {
        var value: Value
        var title: String
        var accessibilityLabel: String?
        var help: String?
        var isEnabled = true
        var symbol: String?
        var showsTitleWithSymbol = false
    }

    var role: NSSegmentedControl.Role = .valueSelection
    @Binding var selection: Value
    let segments: [Segment]
    var size: GraphiteButtonStyle.Size = .regular
    var fillsWidth = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var controlSize: ControlSize {
        switch size {
        case .small: .regular
        case .regular: .large
        case .large: .extraLarge
        }
    }

    private var selectedIndex: Int {
        let value = selection
        return segments.firstIndex { $0.value == value } ?? -1
    }

    var body: some View {
        Control(role: role, segments: segments, selected: selectedIndex, fillsWidth: fillsWidth, choose: choose)
            .controlSize(controlSize)
            .fixedSize(horizontal: !fillsWidth, vertical: true)
            .glassPickerBackground()
    }

    private func choose(_ index: Int) -> Int {
        if segments.indices.contains(index), segments[index].isEnabled, selection != segments[index].value {
            withAnimation(reduceMotion ? nil : Graphite.Motion.quick) {
                selection = segments[index].value
            }
        }
        return selectedIndex
    }

    private struct Control: NSViewRepresentable {
        let role: NSSegmentedControl.Role
        let segments: [Segment]
        let selected: Int
        let fillsWidth: Bool
        let choose: (Int) -> Int

        func makeCoordinator() -> Coordinator { Coordinator() }

        func makeNSView(context: Context) -> NSSegmentedControl {
            let control = NSSegmentedControl()
            control.trackingMode = .selectOne
            control.borderShape = .capsule
            control.target = context.coordinator
            control.action = #selector(Coordinator.select(_:))
            return control
        }

        func updateNSView(_ control: NSSegmentedControl, context: Context) {
            context.coordinator.choose = choose
            if control.isEnabled != context.environment.isEnabled { control.isEnabled = context.environment.isEnabled }
            if control.role != role { control.role = role }
            let distribution: NSSegmentedControl.Distribution = fillsWidth ? .fillEqually : .fill
            if control.segmentDistribution != distribution { control.segmentDistribution = distribution }
            if context.coordinator.segments != segments {
                updateSegments(in: control)
                context.coordinator.segments = segments
            }
            if control.selectedSegment != selected { control.selectedSegment = selected }
        }

        private func updateSegments(in control: NSSegmentedControl) {
            if control.segmentCount != segments.count { control.segmentCount = segments.count }
            for (index, segment) in segments.enumerated() {
                var image = segment.symbol.flatMap {
                    NSImage(systemSymbolName: $0, accessibilityDescription: segment.accessibilityLabel ?? segment.title)
                }
                // AppKit dims a palette symbol when a tab is disabled, but leaves a template at full brightness.
                if !segment.isEnabled {
                    image = image?.withSymbolConfiguration(.init(paletteColors: [.labelColor]))
                }
                control.setImage(image, forSegment: index)
                control.setLabel(image == nil || segment.showsTitleWithSymbol ? segment.title : "", forSegment: index)
                control.setToolTip(segment.help, forSegment: index)
                control.setEnabled(segment.isEnabled, forSegment: index)
            }
            // A visible title takes precedence over the image description in AppKit.
            let children = control.cell?.accessibilityChildren() ?? []
            for (segment, child) in zip(segments, children) {
                (child as? NSAccessibilityProtocol)?.setAccessibilityLabel(segment.accessibilityLabel ?? segment.title)
            }
        }

        func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSSegmentedControl, context: Context) -> CGSize? {
            var size = nsView.intrinsicContentSize
            if fillsWidth, let width = proposal.width, width.isFinite { size.width = width }
            return size
        }

        @MainActor final class Coordinator {
            var segments: [Segment] = []
            var choose: ((Int) -> Int)?

            @objc func select(_ sender: NSSegmentedControl) {
                guard sender.isEnabled, let choose else { return }
                // AppKit selects first. A rejected binding write won't trigger updateNSView.
                let selected = choose(sender.selectedSegment)
                if sender.selectedSegment != selected { sender.selectedSegment = selected }
            }
        }
    }
}

struct GlassSwatch<Label: View>: View {
    let isSelected: Bool
    let isEdited: Bool
    let lens: Namespace.ID
    let action: () -> Void
    @ViewBuilder let label: Label
    @State private var isHovered = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            label
                .frame(width: 24, height: 24)
                .overlay(alignment: .topTrailing) {
                    if isEdited {
                        Circle().fill(Graphite.selection).frame(width: 4, height: 4).padding(3)
                    }
                }
                .frame(maxWidth: .infinity)
                .background(Capsule().fill(Graphite.ink(isHovered && !isSelected ? 0.06 : 0)))
                .glassSelection(isSelected, in: lens)
                .opacity(isEnabled ? 1 : 0.42)
                .contentShape(Rectangle())
        }
        .buttonStyle(MaskPressStyle())
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isHovered)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

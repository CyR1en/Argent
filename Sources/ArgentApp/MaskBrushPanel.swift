import ArgentCore
import ArgentRoll
import SwiftUI

struct MaskBrushOptions: View {
    @Environment(RollModel.self) private var model

    var body: some View {
        let brush = model.maskEditor.brush
        VStack(alignment: .leading, spacing: Graphite.Metric.s) {
            InspectorSectionHeader(title: "Brush")
            VStack(spacing: AdjustRowMetric.rowSpacing) {
                row(.brushSize, help: "The brush’s width, as a share of the picture’s longer side. ] and [ change it.", \.size)
                row(.brushFeather, help: "How far in from its edge the brush’s softness reaches. Shift-] and Shift-[ change it.", \.feather)
                row(.brushFlow, help: "How much one stroke lays down; strokes over it build up. The number keys set it, 1 to 0.", \.flow)
            }
            HStack(spacing: Graphite.Metric.s) {
                MaskCheck(title: "Erase", isOn: brush.settings.erase,
                          help: "Strokes take this brush’s paint away. Holding Option as you press does the same for one stroke.") {
                    brush.settings.erase.toggle()
                }
                Spacer(minLength: 0)
                MaskCheck(title: "Follow edges", isOn: brush.settings.followEdges,
                          help: "Strokes keep to the color under the brush’s center, and snap to the picture’s edges as they end. A turns it on or off.") {
                    model.toggleFollowEdges()
                }
            }
        }
    }

    private func row(_ spec: AdjustmentSliderSpec, help: String, _ setting: WritableKeyPath<MaskBrushSettings, Float>) -> some View {
        let brush = model.maskEditor.brush
        return ManualAdjustmentRow(spec: spec, help: help,
                                   value: Binding(get: { spec.snapped(brush.settings[keyPath: setting]) },
                                                  set: { brush.settings[keyPath: setting] = spec.snapped($0) }),
                                   snapshot: brush.settings, beginGesture: {}, endGesture: {})
    }
}

struct MaskBrushPendingRow: View {
    enum Kind: Equatable {
        case mask(String)
        case component(MaskOperation)
    }

    let kind: Kind

    var body: some View {
        let isMask = { if case .mask = kind { true } else { false } }()
        // The row a stroke puts here takes this one's place.
        let shape = RoundedRectangle(cornerRadius: isMask ? MaskRow.radius : MaskComponentRow.radius, style: .continuous)
        HStack(spacing: Graphite.Metric.s) {
            Image(systemName: MaskTile.brush.symbol)
                .font(.system(size: isMask ? 14 : 12, weight: .light))
                .foregroundStyle(Graphite.secondaryText)
                .frame(width: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: title)
                    .font(Graphite.Typeface.label.weight(isMask ? .medium : .regular))
                    .foregroundStyle(Graphite.text)
                    .lineLimit(1)
                if isMask {
                    Text(verbatim: MaskCopy.brushPending)
                        .font(Graphite.Typeface.caption)
                        .foregroundStyle(Graphite.secondaryText)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if case .component(let operation) = kind {
                Text(verbatim: MaskCopy.brushPending)
                    .font(Graphite.Typeface.caption)
                    .foregroundStyle(Graphite.secondaryText)
                Image(systemName: operation.symbol)
                    .font(.system(size: 11, weight: .light))
                    .foregroundStyle(Graphite.secondaryText)
                    .accessibilityHidden(true)
            }
        }
        .padding(.leading, isMask ? MaskRow.leading : MaskComponentRow.leading)
        .padding(.trailing, 8)
        .frame(height: isMask ? MaskRow.height : MaskComponentRow.height)
        .background { shape.fill(Graphite.selection.opacity(0.09)) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(MaskCopy.brushPending)
        // Without a trait its role is unknown, and VoiceOver goes past it.
        .accessibilityAddTraits(.isStaticText)
    }

    private var title: String {
        switch kind {
        case .mask(let name): name
        case .component(let operation): "\(operation.title) Brush"
        }
    }
}

extension RollModel {
    func brushPendingRow(on frame: Frame) -> MaskBrushPendingRow.Kind? {
        if let making = maskEditor.brush.making, making.frame == frame.url, let index = making.target.component,
           let mask = mask(making.target.mask, for: frame), mask.components.indices.contains(index) {
            return index == 0 ? .mask(maskName(making.target.mask, for: frame)) : .component(mask.components[index].operation)
        }
        guard brushIsPending(on: frame) else { return nil }
        if let operation = maskEditor.pendingOperation { return .component(operation) }
        return .mask(nextBrushName(for: frame))
    }

    private func nextBrushName(for frame: Frame) -> String {
        let names = Set(masks(for: frame).map { maskName($0.id, for: frame) })
        var number = 1
        while names.contains("Brush \(number)") { number += 1 }
        return "Brush \(number)"
    }
}

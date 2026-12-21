import ArgentCore
import ArgentRoll
import SwiftUI

enum MaskTile: String, CaseIterable, Sendable {
    case brush, linear, radial, subject, sky, person, background

    static let draw: [MaskTile] = [.brush, .linear, .radial]
    static let find: [MaskTile] = [.subject, .sky, .person, .background]

    var title: String {
        switch self {
        case .brush: "Brush"
        case .linear: "Linear"
        case .radial: "Radial"
        case .subject: "Subject"
        case .sky: "Sky"
        case .person: "Person"
        case .background: "Background"
        }
    }

    var symbol: String {
        switch self {
        case .brush: "paintbrush.pointed"
        case .linear: "square.bottomhalf.filled"
        case .radial: "circle.circle"
        case .subject: "figure.stand"
        case .sky: "cloud"
        case .person: "person"
        case .background: "photo"
        }
    }

    var tool: MaskEditor.Tool? {
        switch self {
        case .brush: .brush
        case .linear: .linear
        case .radial: .radial
        case .subject, .sky, .person, .background: nil
        }
    }

    var smartKind: SmartKind? {
        switch self {
        case .sky: .sky
        case .subject: .subject
        case .person: .person
        case .background: .background
        case .brush, .linear, .radial: nil
        }
    }

    private var key: MaskKey? {
        switch self {
        case .brush: MaskKeys.newBrush
        case .linear: MaskKeys.newLinear
        case .radial: MaskKeys.newRadial
        case .subject, .sky, .person, .background: nil
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .linear: "Add linear gradient mask"
        case .radial: "Add radial gradient mask"
        default: "Add \(title.lowercased()) mask"
        }
    }

    func help(preparing: String?) -> String {
        if let preparing { return preparing }
        let does = switch self {
        case .brush: "Paint a mask."
        case .linear: "Draw a linear gradient."
        case .radial: "Draw a radial gradient."
        case .subject: "Find the subject and mask it."
        case .sky: "Find the sky and mask it."
        case .person: "Find the people and mask them."
        case .background: "Find the background and mask it."
        }
        return key?.chord.map { "\(does) \($0.words)." } ?? does
    }
}

enum MaskTileAvailability: Equatable, Sendable {
    case live
    case waiting(String)
    case unavailable(String)
    case offersModels(String)

    var isLive: Bool { self == .live }
    var isEnabled: Bool {
        switch self {
        case .live, .offersModels: true
        case .waiting, .unavailable: false
        }
    }

    var reason: String? {
        switch self {
        case .live: nil
        case .waiting(let why), .unavailable(let why), .offersModels(let why): why
        }
    }

    static func of(_ tile: MaskTile, frame: String?, smart: SmartAvailability?) -> MaskTileAvailability {
        if tile.smartKind != nil, case .needsModels(let why) = smart { return .offersModels(why) }
        if tile.smartKind != nil, let why = (smart ?? .unavailable("Smart masks are not available.")).reason { return .unavailable(why) }
        if let frame { return .waiting(frame) }
        return .live
    }
}

enum MaskCopy {
    static let needsUpdate = "Update Automatic Baseline to add masks to this older edit."
    static let isFull = "A frame holds \(MaskSet.maximumMasks) masks at most."

    static let brushPending = "Ready to paint"

    static func isChosen(_ tile: MaskTile, tool: MaskEditor.Tool?, operation: MaskOperation?) -> Bool {
        tile.tool != nil && tile.tool == tool && operation == nil
    }
}

struct MaskPicker: View {
    let frame: Frame
    @Environment(RollModel.self) private var model

    private static let gap: CGFloat = 6

    var body: some View {
        let preparing = model.adjustPreparation(for: frame), canAdd = model.canAddMask(frame)
        let waiting = canAdd ? nil : preparing ?? frameReason
        VStack(alignment: .leading, spacing: 0) {
            InspectorSectionHeader(title: "Draw")
                .padding(.bottom, AdjustRowMetric.rowSpacing)
            HStack(spacing: Self.gap) {
                ForEach(MaskTile.draw, id: \.self) { tile in
                    button(tile, waiting: waiting) { face(tile) }
                }
            }
            InspectorSectionHeader(title: "Find")
                .padding(.top, Graphite.Metric.m)
                .padding(.bottom, AdjustRowMetric.rowSpacing)
            VStack(spacing: Self.gap) {
                ForEach(0..<(MaskTile.find.count + 1) / 2, id: \.self) { row in
                    HStack(spacing: Self.gap) {
                        ForEach(MaskTile.find.dropFirst(row * 2).prefix(2), id: \.self) { tile in
                            button(tile, waiting: waiting) { face(tile) }
                        }
                    }
                }
            }
            if let preparing {
                StatusLabel(symbol: "hourglass", text: preparing, isBusy: true, isCompact: true)
                    .padding(.top, Graphite.Metric.m)
            } else if model.masks(for: frame).count >= MaskSet.maximumMasks {
                Text(verbatim: MaskCopy.isFull)
                    .font(Graphite.Typeface.small)
                    .foregroundStyle(Graphite.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, Graphite.Metric.m)
            }
        }
    }

    private func face(_ tile: MaskTile) -> some View {
        let isChosen = MaskCopy.isChosen(tile, tool: model.maskEditor.tool, operation: model.maskEditor.pendingOperation)
        return HStack(spacing: 7) {
            Image(systemName: tile.symbol)
                .font(.system(size: 13, weight: .light))
                .foregroundStyle(isChosen ? AnyShapeStyle(Graphite.selection) : AnyShapeStyle(.secondary))
                .frame(width: 16)
                .accessibilityHidden(true)
            Text(verbatim: tile.title)
                .font(Graphite.Typeface.small)
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.horizontal, 9)
        .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
    }

    private var frameReason: String {
        if model.maskCompilerGate(for: frame) == .needsUpdate { return MaskCopy.needsUpdate }
        if model.masks(for: frame).count >= MaskSet.maximumMasks { return MaskCopy.isFull }
        return model.manualIssue(for: frame) ?? "This frame cannot be adjusted now."
    }

    private func button(_ tile: MaskTile, waiting: String?, @ViewBuilder label: () -> some View) -> some View {
        let editor = model.maskEditor
        let availability = MaskTileAvailability.of(tile, frame: waiting, smart: tile.smartKind.map(model.smartAvailability))
        return Button {
            if case .offersModels = availability {
                model.showMaskModels()
                return
            }
            if let tool = tile.tool { model.perform(.newMask(tool)) }
            if let kind = tile.smartKind { model.addSmartMask(kind, for: frame) }
        } label: { label() }
            .buttonStyle(MaskTileStyle(isChosen: MaskCopy.isChosen(tile, tool: editor.tool, operation: editor.pendingOperation)))
            .disabled(!availability.isEnabled)
            .help(availability.reason ?? tile.help(preparing: nil))
            .accessibilityLabel(tile.accessibilityLabel)
            .accessibilityValue(availability.reason ?? "")
            .accessibilityAddTraits(MaskCopy.isChosen(tile, tool: editor.tool, operation: editor.pendingOperation) ? .isSelected : [])
    }
}

struct MaskTileStyle: ButtonStyle {
    static let restInk = 0.05, hoverInk = 0.08, pressedInk = 0.10
    static let disabledInk = 0.0
    static let disabledDash: [CGFloat] = [3, 3]

    var isChosen = false

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, isChosen: isChosen)
    }

    private struct Face: View {
        let configuration: Configuration
        let isChosen: Bool
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.colorSchemeContrast) private var contrast
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var isHovered = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: Graphite.Metric.controlRadius, style: .continuous)
            configuration.label
                .foregroundStyle(isEnabled ? Graphite.text : Graphite.tertiaryText)
                .background {
                    shape.fill(Graphite.ink(!isEnabled ? disabledInk : configuration.isPressed || isChosen ? pressedInk : isHovered ? hoverInk : restInk))
                }
                .overlay {
                    if !isEnabled {
                        shape.strokeBorder(contrast == .increased ? Graphite.strongBorder : Graphite.border,
                                           style: StrokeStyle(lineWidth: 1, dash: disabledDash))
                    } else {
                        shape.strokeBorder(contrast == .increased ? Graphite.strongBorder : Graphite.border, lineWidth: 1)
                    }
                }
                .contentShape(shape)
                .onHover { isHovered = $0 }
                .focusEffectDisabled()
                .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isHovered)
        }
    }
}

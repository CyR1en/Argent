import SwiftUI

struct SheetFilterBar: View {
    @Environment(RollModel.self) private var model

    var body: some View {
        let total = model.roll?.frames.count ?? 0
        let flagged = model.flaggedCount
        ViewThatFits(in: .horizontal) {
            row(total: total, flagged: flagged, showsSize: true)
            row(total: total, flagged: flagged, showsSize: false)
        }
    }

    private func row(total: Int, flagged: Int, showsSize: Bool) -> some View {
        HStack(spacing: Graphite.Metric.m) {
            GraphiteSegmented(role: .tabs, selection: Binding(get: { model.flagFilter }, set: { model.showFrames($0) }),
                              segments: FlagFilter.allCases.map { filter in
                                  .init(value: filter, title: Self.title(filter, total: total, flagged: flagged),
                                        accessibilityLabel: Self.accessibilityLabel(filter, total: total, flagged: flagged),
                                        help: Self.help(filter))
                              },
                              size: .regular)
                .disabled(!model.canChangeFilter)
                .fixedSize()
                .accessibilityLabel("Show")
            if model.workspacePage == .roll {
                SheetFlagButton()
            }
            Spacer(minLength: Graphite.Metric.m)
            GraySurroundToggle()
            if showsSize { ThumbnailSizeControl() }
        }
        .padding(.horizontal, Graphite.Metric.edge)
        .padding(.top, 14)
        .padding(.bottom, 8)
        .frame(height: Self.height)
    }

    static let height: CGFloat = 14 + 32 + 8

    static func count(_ filter: FlagFilter, total: Int, flagged: Int) -> Int {
        switch filter {
        case .all: total
        case .flagged: flagged
        case .unflagged: max(0, total - flagged)
        }
    }

    static func title(_ filter: FlagFilter, total: Int, flagged: Int) -> String {
        "\(name(filter)) \(count(filter, total: total, flagged: flagged))"
    }

    static func accessibilityLabel(_ filter: FlagFilter, total: Int, flagged: Int) -> String {
        let count = count(filter, total: total, flagged: flagged)
        return "\(name(filter)), \(count == 1 ? "1 frame" : "\(count) frames")"
    }

    static func help(_ filter: FlagFilter) -> String {
        switch filter {
        case .all: "Show every frame of the roll; Develop develops them all. Control-Command-0."
        case .flagged: "Show the flagged frames only; Develop develops just those. Control-Command-1."
        case .unflagged: "Show the frames not flagged only; Develop develops just those. Control-Command-2."
        }
    }

    private static func name(_ filter: FlagFilter) -> String {
        filter == .all ? "All" : filter.title
    }
}

private struct SheetFlagButton: View {
    @Environment(RollModel.self) private var model

    var body: some View {
        let selection = model.selectionFlag
        let verb = selection.isFlagged ? "Unflag" : "Flag"
        let title = selection.isSeveral ? "\(verb) \(model.selected.count)" : verb
        Button { model.flagSelection(nil) } label: {
            Label(title, systemImage: selection.isFlagged ? "flag.fill" : "flag")
                .labelStyle(GraphiteActionLabelStyle())
                .monospacedDigit()
                .frame(minWidth: 62)
        }
        .buttonStyle(.graphite(.secondary))
        .disabled(!selection.isKnown || !model.canChangeFlags || model.isSheetShown)
        .help("\(verb) the selected \(selection.isSeveral ? "frames" : "frame"). F.")
        .accessibilityLabel(selection.isSeveral ? "\(verb) \(model.selected.count) selected frames" : "\(verb) selected frame")
    }
}

struct ThumbnailSizeControl: View {
    @Environment(RollModel.self) private var model

    var body: some View {
        HStack(spacing: 10) {
            Button { model.changeSize(by: -1) } label: { SizeSquare(side: 11) }
                .buttonStyle(SizeSquareStyle())
                .disabled(!model.canChangeSize(by: -1))
                .help("Smaller thumbnails. Command-Minus, or pinch in.")
                .accessibilityLabel("Smaller Thumbnails")
            StepSlider(step: model.sizeStep, count: Metrics.thumbnailWidths.count) { target in
                model.changeSize(by: target - model.sizeStep)
            }
            .accessibilityRepresentation {
                Slider(value: Binding(get: { Double(model.sizeStep) },
                                      set: { model.changeSize(by: Int($0.rounded()) - model.sizeStep) }),
                       in: 0...Double(Metrics.thumbnailWidths.count - 1), step: 1) {
                    Text("Thumbnail size")
                }
            }
            .accessibilityValue(Self.sizeName(model.sizeStep))
            .help("Thumbnail size. Command-Plus and Command-Minus, or pinch.")
            Button { model.changeSize(by: 1) } label: { SizeSquare(side: 16) }
                .buttonStyle(SizeSquareStyle())
                .padding(.trailing, -3)
                .disabled(!model.canChangeSize(by: 1))
                .help("Larger thumbnails. Command-Plus, or pinch out.")
                .accessibilityLabel("Larger Thumbnails")
        }
    }

    static func sizeName(_ step: Int) -> String {
        let names = ["Small", "Medium", "Large", "Largest"]
        return names.indices.contains(step) ? names[step] : "\(step + 1) of \(Metrics.thumbnailWidths.count)"
    }
}

private struct SizeSquare: View {
    let side: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: side > 12 ? 3.5 : 2.5, style: .continuous)
            .strokeBorder(lineWidth: 1.3)
            .frame(width: side, height: side)
            .frame(width: 22, height: 22)
            .contentShape(Rectangle())
    }
}

private struct SizeSquareStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        SizeSquareButton(configuration: configuration)
    }

    private struct SizeSquareButton: View {
        let configuration: ButtonStyle.Configuration
        @Environment(RollModel.self) private var model
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .foregroundStyle(model.onSheet(isHovered || configuration.isPressed ? Graphite.text : Graphite.secondaryText))
                .opacity(isEnabled ? 1 : 0.42)
                .onHover { isHovered = $0 }
                .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isHovered)
                .focusEffectDisabled()
                .pressSpring(configuration.isPressed, depth: 0.86)
        }
    }
}

private struct StepSlider: View {
    let step: Int
    let count: Int
    let change: (Int) -> Void
    @Environment(RollModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var isHovered = false
    @State private var held: CGFloat?
    @State private var lean: CGFloat = 0
    @State private var upright: Task<Void, Never>?

    private let trackWidth: CGFloat = 106
    private let knob: CGFloat = 13
    private static let lens: CGFloat = 23
    private static let mostLean: CGFloat = 0.26
    private static let leanSpeed: CGFloat = 900

    var body: some View {
        let span = trackWidth - knob
        let rest = count > 1 ? CGFloat(step) / CGFloat(count - 1) : 0
        let fraction = held ?? rest
        let grown: CGFloat = reduceMotion ? 1 : held != nil ? Self.lens / knob : isHovered ? 1.22 : 1
        ZStack(alignment: .leading) {
            Capsule()
                .fill(model.onSheet(Graphite.ink(1)).opacity(contrast == .increased ? 0.55 : 0.36))
                .frame(height: 3)
            Circle()
                .fill(Color.white.opacity(isHovered ? 0.12 : 0))
                .frame(width: knob, height: knob)
                .glassEffect(Graphite.primaryGlass(), in: Circle())
                .scaleEffect(x: grown * (1 + lean), y: grown * (1 - lean / 2))
                .animation(reduceMotion ? nil : (held != nil ? Graphite.Motion.grab : isHovered ? Graphite.Motion.swell
                                                 : Graphite.Motion.spring(0.44, 0.7)), value: grown)
                .animation(reduceMotion ? nil : Graphite.Motion.swell, value: lean)
                .offset(x: span * fraction)
                .animation(reduceMotion ? nil
                           : held != nil ? Graphite.Motion.follow : Graphite.Motion.spring(0.36, 0.62), value: fraction)
        }
        .frame(width: trackWidth, height: 22)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    guard count > 1, span > 0 else { return }
                    let position = min(max(0, (value.location.x - knob / 2) / span), 1)
                    if !reduceMotion {
                        held = position
                        lean(with: value.velocity.width)
                    }
                    let target = Int((position * CGFloat(count - 1)).rounded())
                    if target != step { change(target) }
                }
                .onEnded { _ in
                    held = nil
                    upright?.cancel()
                    lean = 0
                }
        )
        .onDisappear { upright?.cancel() }
    }

    private func lean(with speed: CGFloat) {
        let wanted = min(Self.mostLean, abs(speed) / Self.leanSpeed)
        if abs(wanted - lean) > 0.02 { lean = wanted }
        upright?.cancel()
        upright = Task {
            try? await Task.sleep(for: .milliseconds(90))
            if !Task.isCancelled { lean = 0 }
        }
    }
}

private struct GraySurroundToggle: View {
    @Environment(RollModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button { model.graySurround.toggle() } label: {
            Image(systemName: "circle.lefthalf.filled")
                .font(.system(size: 13, weight: .light))
                .rotationEffect(.degrees(model.graySurround ? 180 : 0))
                .animation(reduceMotion ? nil : Graphite.Motion.spring(0.5, 0.7), value: model.graySurround)
        }
        .buttonStyle(.graphite(.icon, size: .small, isOn: model.graySurround))
        .help("Judge the photographs against an 18 percent gray surround. Shift-Command-G.")
        .accessibilityLabel("Gray surround")
        .accessibilityValue(model.graySurround ? "On" : "Off")
        .accessibilityAddTraits(.isToggle)
    }
}

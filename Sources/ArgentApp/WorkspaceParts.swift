import ArgentRoll
import SwiftUI

struct TitleStrip: View {
    var stockBuilder: StockBuilderSession?
    @Environment(RollModel.self) private var model
    @Environment(AgentState.self) private var agents: AgentState?

    var body: some View {
        Group {
            if model.onboarding.isPresented {
                TitleStripLayout { Wordmark() }
            } else if let stockBuilder {
                TitleStripLayout {
                    Wordmark()
                    ContextTitle(title: "Stock Builder",
                                 subtitle: [stockBuilder.shownName, stockBuilder.frame?.name].compactMap { $0 }.joined(separator: " · "))
                    if AgentTitleButton.isVisible(in: agents) { AgentTitleButton(compact: false) }
                }
            } else if model.workspacePage == .roll || model.workspacePage == .develop, model.roll != nil {
                WorkspaceTopBar()
            } else if model.workspacePage == .importReview {
                ImportTopBar()
            } else {
                TitleStripLayout {
                    Wordmark()
                    if AgentTitleButton.isVisible(in: agents) {
                        Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
                        AgentTitleButton(compact: false)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: Graphite.Metric.titleStripHeight)
        .background {
            Color.clear
                .contentShape(Rectangle())
                .gesture(WindowDragGesture())
        }
    }
}

struct ArgentMark: View {
    var text: Color?
    var chrome: Color?

    var body: some View {
        HStack(spacing: 0.5) {
            Color(red: 201 / 255, green: 117 / 255, blue: 64 / 255)
            text ?? Graphite.text
        }
        .frame(width: 20, height: 20)
        .clipShape(.rect(cornerRadius: 4))
        .overlay {
            HStack(spacing: 0.5) {
                Color(red: 1, green: 202 / 255, blue: 145 / 255)
                chrome ?? Graphite.chrome
            }
            .frame(width: 11.5, height: 11.5)
            .clipShape(Circle())
        }
        .accessibilityHidden(true)
    }
}

struct Wordmark: View {
    var body: some View {
        HStack(spacing: Graphite.Metric.s) {
            ArgentMark()
            Text("Argent")
                .font(Graphite.Typeface.wordmark)
                .tracking(-0.6)
                .foregroundStyle(Graphite.shellText)
                .accessibilityAddTraits(.isHeader)
        }
        .fixedSize()
        .allowsHitTesting(false)
    }
}

struct TitleStripLayout: Layout {
    var leading = Graphite.Metric.titleStripLeading
    var trailing = Graphite.Metric.workspaceInset + Graphite.Metric.edge
    var spacing = Graphite.Metric.l

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let ideal = subviews.map { $0.sizeThatFits(.unspecified) }
        let height = ideal.map(\.height).max() ?? 0
        let lead = ideal.first?.width ?? 0
        let trail = subviews.count > 2 ? ideal[2].width : 0
        let center = subviews.count > 1 ? ideal[1].width : 0
        let side = max(leading + lead, trailing + trail) + spacing
        return CGSize(width: proposal.width ?? (2 * side + center), height: proposal.height ?? height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let first = subviews.first else { return }
        let lead = first.sizeThatFits(.unspecified)
        first.place(at: CGPoint(x: bounds.minX + leading, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(lead))
        var roomMax = bounds.maxX - trailing
        if subviews.count > 2 {
            let trail = subviews[2].sizeThatFits(.unspecified)
            subviews[2].place(at: CGPoint(x: roomMax, y: bounds.midY), anchor: .trailing, proposal: ProposedViewSize(trail))
            roomMax -= trail.width + spacing
        }
        guard subviews.count > 1 else { return }
        let roomMin = bounds.minX + leading + lead.width + spacing
        let room = max(0, roomMax - roomMin)
        let center = subviews[1].sizeThatFits(ProposedViewSize(width: room, height: bounds.height))
        let width = min(center.width, room)
        let x = min(max(bounds.midX - width / 2, roomMin), roomMax - width)
        subviews[1].place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(width: width, height: center.height))
    }
}

struct WorkspaceTopBar: View {
    typealias Context = (title: String, subtitle: String, shortSubtitle: String?, detail: String, badge: String?)

    /// What there is room for, the most first.
    private enum Form { case detailed, full, compact }

    @Environment(RollModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(AgentState.self) private var agents: AgentState?
    @Namespace private var glass

    @State private var showsReady = false
    @State private var form: Form?

    var body: some View {
        let context = Self.context(model, showsReady: showsReady)
        GlassEffectContainer(spacing: Graphite.Metric.xs) {
            strip(context, form ?? .full)
        }
        // Tried on out of sight. Shown by `ViewThatFits`, each form has buttons of its own, and going from one to another
        // puts all the glass out and forms it again.
        .background {
            ViewThatFits(in: .horizontal) {
                if model.isFrameOpen { fitting(context, .detailed) }
                fitting(context, .full)
                fitting(context, .compact)
            }
            .hidden()
        }
        .animation(reduceMotion ? nil : Graphite.Motion.reshape, value: model.isFrameOpen)
        .task(id: model.isBalanced) {
            showsReady = model.isBalanced
            guard showsReady else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            showsReady = false
        }
    }

    private func fitting(_ context: Context, _ form: Form) -> some View {
        strip(context, form, isTried: true).onAppear {
            withAnimation(reduceMotion || self.form == nil ? nil : Graphite.Motion.reshape) { self.form = form }
        }
    }

    private func strip(_ context: Context, _ form: Form, isTried: Bool = false) -> some View {
        let compact = form == .compact
        let exposure = form == .detailed ? model.shownFrame.map(RollHeading.exposure) ?? [] : []
        return TitleStripLayout {
            Wordmark()
            ContextTitle(title: context.title, subtitle: ([context.subtitle] + exposure).joined(separator: " · "),
                         shortSubtitle: context.shortSubtitle,
                         detail: context.detail, badge: context.badge)
                // The words change with the frame and again with the form. Still fading from the first, one title would swing aside.
                .id(form)
                .transition(.identity)
            if model.workspacePage == .roll {
                HStack(spacing: Graphite.Metric.xs) {
                    if AgentTitleButton.isVisible(in: agents) {
                        AgentTitleButton(compact: compact, isTried: isTried)
                    }
                    WorkspaceViewPicker()
                    if model.isFrameOpen {
                        CompareTitleButton(compact: compact)
                            .glassEffectID(isTried ? nil : "compare", in: glass)
                            .glassEffectTransition(.matchedGeometry)
                            .transition(reduceMotion ? .identity : .opacity)
                    }
                    AdjustTitleButton(compact: compact)
                        .glassEffectID(isTried ? nil : "adjust", in: glass)
                    DevelopTitleButton()
                }
                .fixedSize()
            } else if AgentTitleButton.isVisible(in: agents) {
                AgentTitleButton(compact: compact, isTried: isTried)
                    .fixedSize()
            }
        }
    }

    static func context(_ model: RollModel, showsReady: Bool = false) -> Context {
        guard let roll = model.roll else { return ("Argent", "", nil, "", nil) }
        let (count, summary) = RollHeading.summary(model)
        let ready = showsReady && model.isBalanced && model.films != nil
        let status = ready ? ["Auto ready"] : model.isBalancing && !model.isDeveloping ? ["Balancing roll…"] : []
        let detail = ready ? summary + " · Auto ready" : summary
        if let frame = model.shownFrame {
            var parts = [count, frame.name]
            if let merge = frame.merge { parts.append(RollModel.framesText(merge.members.count)) }
            if model.isNeutralShown { parts.append("Neutral RAW") }
            if !model.isDeveloping, model.lastDevelop?.failure(for: frame.url) != nil { parts.append("Not developed") }
            if model.hasManualAdjustments(frame) { parts.append("Edited") } else if model.isOverridden(frame) { parts.append("Own settings") }
            if model.isFlagged(frame) { parts.append("Flagged") }
            parts += status
            return (roll.name, parts.joined(separator: " · "), parts.dropFirst().joined(separator: " · "),
                    "\(frame.name), \(detail)", nil)
        }
        return (roll.name, ([count] + status).joined(separator: " · "), nil, detail, nil)
    }
}

enum DevelopTarget: Equatable {
    case roll(FlagFilter)
    case selected(Int)
    case frame
    case progress

    @MainActor init(_ model: RollModel) {
        if model.isDeveloping { self = .progress }
        else if model.isFrameOpen { self = .frame }
        else if model.hasSeveralSelected { self = .selected(model.selected.count) }
        else { self = .roll(model.flagFilter) }
    }

    var title: String {
        switch self {
        case .roll(.all): "Develop roll…"
        case .roll(.flagged): "Develop flagged…"
        case .roll(.unflagged): "Develop unflagged…"
        case .selected(let count): "Develop \(count) selected…"
        case .frame: "Develop frame…"
        case .progress: "View progress"
        }
    }

    @MainActor func isEnabled(_ model: RollModel) -> Bool {
        guard model.workspacePage == .roll, !model.isSheetShown else { return false }
        switch self {
        case .selected, .frame: return model.selectionFlag.canDevelopFrame
        case .roll: return model.isDevelopEntryAvailable()
        case .progress: return true
        }
    }

    @MainActor func open(_ model: RollModel) {
        guard self == DevelopTarget(model), isEnabled(model) else { return }
        switch self {
        case .selected, .frame: model.developSelection()
        case .roll, .progress: model.showDevelopPage()
        }
    }
}

struct DevelopTitleButton: View {
    @Environment(RollModel.self) private var model

    var body: some View {
        let target = DevelopTarget(model)
        Button { target.open(model) } label: {
            ZStack {
                // As wide on the roll as with a frame open, so that opening one leaves Adjust where it was pressed.
                label(.frame).hidden()
                label(.roll(model.flagFilter)).hidden()
                label(target)
            }
        }
        .buttonStyle(.graphite(.primary))
        .disabled(!target.isEnabled(model))
        .help(target == .progress ? "Show the current develop." : "Review output settings before developing. Command-D opens the full Develop page.")
    }

    private func label(_ target: DevelopTarget) -> some View {
        Label {
            Text(verbatim: target.title).contentTransition(.numericText())
        } icon: {
            Image(systemName: target == .progress ? "progress.indicator" : "square.and.arrow.up")
        }
        .labelStyle(GraphiteActionLabelStyle())
    }
}

private struct WorkspaceViewPicker: View {
    @Environment(RollModel.self) private var model

    var body: some View {
        GraphiteSegmented(role: .tabs, selection: Binding(get: { model.isFrameOpen }, set: { opens in
            if opens { model.showFrame() } else { model.showRoll() }
        }), segments: [
            .init(value: false, title: "Contact sheet", help: "Show the contact sheet. Command-Up Arrow.", symbol: "square.grid.2x2"),
            .init(value: true, title: "Single frame", help: "Open the selected frame. Return or Command-Down Arrow.",
                  isEnabled: model.isFrameOpen || model.canOpenFrame, symbol: "photo")
        ], size: .regular)
        .fixedSize()
    }
}

private struct CompareTitleButton: View {
    let compact: Bool
    @Environment(RollModel.self) private var model

    var body: some View {
        Button { model.isSplitComparing.toggle() } label: {
            Label("Compare", systemImage: "rectangle.split.2x1")
                .labelStyle(GraphiteActionLabelStyle(iconOnly: compact))
                .foregroundStyle(Graphite.shellText)
        }
        .buttonStyle(.graphite(compact ? .icon : .secondary, isOn: model.isSplitComparing))
        .disabled(model.films == nil)
        .help("Compare the neutral RAW and film side by side, split by a divider you drag. Shift-Command-C. Hold Space for the whole neutral RAW.")
        .accessibilityLabel("Split compare")
        .accessibilityValue(model.isSplitComparing ? "On" : "Off")
    }
}

private struct AdjustTitleButton: View {
    var compact = false
    @Environment(RollModel.self) private var model

    var body: some View {
        let isOn = model.isFrameOpen && model.isAdjustmentsShown
        Button {
            model.toggleAdjust()
        } label: {
            Label("Adjust", systemImage: "slider.horizontal.3")
                .labelStyle(GraphiteActionLabelStyle(iconOnly: compact))
                .foregroundStyle(Graphite.shellText)
        }
        .buttonStyle(.graphite(compact ? .icon : .secondary, isOn: isOn))
        .disabled(!model.isFrameOpen && !model.canOpenFrame)
        .help("Adjust: this frame’s \(Self.focuses). Shift-Command-A.")
        .accessibilityLabel("Adjust")
        .accessibilityValue(isOn ? "On" : "Off")
    }

    private static let focuses: String = {
        let titles = AdjustInspectorTab.allCases.map(\.title)
        guard let last = titles.last, titles.count > 1 else { return titles.joined() }
        return titles.dropLast().joined(separator: ", ") + " and " + last
    }()
}

struct GraphiteActionLabelStyle: LabelStyle {
    var iconOnly = false

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.icon.font(.system(size: 14, weight: .light))
            if !iconOnly { configuration.title }
        }
        // As its button widens or narrows, the title shows no further than the glass has come.
        .clipShape(Rectangle().inset(by: -8))
    }
}

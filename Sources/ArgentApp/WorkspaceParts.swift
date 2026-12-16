import ArgentRoll
import SwiftUI

/// The strip across the window's top, one centre line: the window's buttons with "Argent" pinned
/// beside them, what the workspace shows set into the centre as a window's title is
/// (`ContextTitle`), and at the trailing end the view's actions, ending on the workspace's content
/// edge as the docks below do. Its empty room moves the window.
struct TitleStrip: View {
    /// The stock being made, while the Stock Builder has the workspace: the strip then says so, and holds no action.
    var stockBuilder: StockBuilderSession?
    let browser: RollsBrowser
    let rollsNavigation: RollsNavigation?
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
            } else if let rollsNavigation {
                RollsTopBar(browser: browser, navigation: rollsNavigation)
            } else if model.workspacePage == .roll || model.workspacePage == .develop, model.roll != nil {
                WorkspaceTopBar()
            } else if model.workspacePage == .importReview {
                if AgentTitleButton.isVisible(in: agents) {
                    HStack(spacing: 0) {
                        ImportTopBar()
                        AgentTitleButton(compact: true)
                            .padding(.trailing, Graphite.Metric.workspaceInset + Graphite.Metric.edge)
                    }
                } else {
                    ImportTopBar()
                }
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

/// The split negative-and-print emblem beside "Argent" in the title strip.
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

/// "Argent", beside the window's buttons on every page.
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

/// The title strip's parts across the window: "Argent" from `Graphite.Metric.titleStripLeading`, the
/// actions ending on the workspace's content edge, and between them the context centred in the
/// window, as a window's title is, while it clears both ends (the actions may be absent); else moved over to the room between
/// them, and cut short when even that is too narrow. Its ideal width is what the centred title needs,
/// so a `ViewThatFits` around it gives up the actions' titles before the title moves.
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

/// The roll's title strip: "Argent", what the workspace shows centred, and at the trailing end the
/// view switch, Compare in the frame view, Adjust and a way into Develop.
/// The Develop page has none there: its one action is the button at the foot of
/// its panel (`DevelopPageButton`).
struct WorkspaceTopBar: View {
    typealias Context = (title: String, subtitle: String, shortSubtitle: String?, detail: String, badge: String?)

    @Environment(RollModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(AgentState.self) private var agents: AgentState?

    @State private var showsReady = false

    var body: some View {
        let context = Self.context(model, showsReady: showsReady)
        // Keep the actions named ahead of showing extra EXIF. In a narrow window the two editing
        // actions keep their symbols and Develop keeps its name.
        GlassEffectContainer(spacing: Graphite.Metric.xs) {
            ViewThatFits(in: .horizontal) {
                if let frame = model.shownFrame {
                    strip(context, compact: false, exposure: RollHeading.exposure(frame))
                }
                strip(context, compact: false)
                strip(context, compact: true)
            }
        }
        .task(id: model.isBalanced) {
            showsReady = model.isBalanced
            guard showsReady else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            showsReady = false
        }
    }

    private func strip(_ context: Context, compact: Bool, exposure: [String] = []) -> some View {
        TitleStripLayout {
            Wordmark()
            ContextTitle(title: context.title, subtitle: ([context.subtitle] + exposure).joined(separator: " · "),
                         shortSubtitle: context.shortSubtitle,
                         detail: context.detail, badge: context.badge)
            if model.workspacePage == .roll {
                HStack(spacing: Graphite.Metric.xs) {
                    if AgentTitleButton.isVisible(in: agents) {
                        AgentTitleButton(compact: compact)
                    }
                    WorkspaceViewPicker()
                    if model.isFrameOpen {
                        CompareTitleButton(compact: compact)
                            .transition(reduceMotion ? .identity : .opacity)
                    }
                    AdjustTitleButton(compact: compact)
                    DevelopTitleButton()
                }
                .fixedSize()
            } else if AgentTitleButton.isVisible(in: agents) {
                AgentTitleButton(compact: compact)
                    .fixedSize()
            }
        }
        .animation(reduceMotion ? nil : Graphite.Motion.reshape, value: model.isFrameOpen)
    }

    /// The subtitle keeps the count or frame identity while Auto works. Its confirmation expires.
    static func context(_ model: RollModel, showsReady: Bool = false) -> Context {
        guard let roll = model.roll else { return ("Argent", "", nil, "", nil) }
        let (count, summary) = RollHeading.summary(model)
        let ready = showsReady && model.isBalanced && model.films != nil
        let status = ready ? ["Auto ready"] : model.isBalancing && !model.isDeveloping ? ["Balancing roll…"] : []
        let detail = ready ? summary + " · Auto ready" : summary
        if let frame = model.shownFrame {
            var parts = [count, frame.name]
            // A merged frame counts the frames it holds: "7 of 20 · DSC04101-merged · 3 frames" (docs/bracket-merge-plan.md, 4.3).
            if let merge = frame.merge { parts.append(RollModel.framesText(merge.members.count)) }
            if model.isNeutralShown { parts.append("Neutral RAW") }
            // What sets this frame apart from the roll, as the heading said before the title strip.
            if !model.isDeveloping, model.lastDevelop?.failure(for: frame.url) != nil { parts.append("Not developed") }
            if model.hasManualAdjustments(frame) { parts.append("Edited") } else if model.isOverridden(frame) { parts.append("Own settings") }
            // In words on the frame's line, not as a badge by the roll's name, which would flag the roll.
            if model.isFlagged(frame) { parts.append("Flagged") }
            parts += status
            // Narrow, the frame's name and state keep their room before its place in the roll does.
            return (roll.name, parts.joined(separator: " · "), parts.dropFirst().joined(separator: " · "),
                    "\(frame.name), \(detail)", nil)
        }
        return (roll.name, ([count] + status).joined(separator: " · "), nil, detail, nil)
    }
}

/// The toolbar names the scope before the click. The rail and Command-D always open the full Develop page.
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

private struct DevelopTitleButton: View {
    @Environment(RollModel.self) private var model

    var body: some View {
        let target = DevelopTarget(model)
        Button { target.open(model) } label: {
            Label(target.title, systemImage: target == .progress ? "progress.indicator" : "square.and.arrow.up")
                .labelStyle(GraphiteActionLabelStyle())
        }
        .buttonStyle(.graphite(.primary))
        .disabled(!target.isEnabled(model))
        .help(target == .progress ? "Show the current develop." : "Review output settings before developing. Command-D opens the full Develop page.")
    }
}

private struct WorkspaceViewPicker: View {
    @Environment(RollModel.self) private var model

    var body: some View {
        GraphiteSegmented(selection: Binding(get: { model.isFrameOpen }, set: { opens in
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

/// The frame's Adjust inspector toggle in the title strip, directly above the inspector column.
/// On the contact sheet it opens the selected frame with its inspector in one motion; in the
/// frame view it toggles the inspector open or closed without leaving the frame.
private struct AdjustTitleButton: View {
    /// The symbol alone, in a narrow workspace.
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

    /// The spine's focuses in its order, read off the spine so the help keeps up with it: "Light, Color, Detail, Curve,
    /// Masks, Remove, Crop and Lens".
    private static let focuses: String = {
        let titles = AdjustInspectorTab.allCases.map(\.title)
        guard let last = titles.last, titles.count > 1 else { return titles.joined() }
        return titles.dropLast().joined(separator: ", ") + " and " + last
    }()
}

/// A symbol and a title on an action, 8 points apart.
struct GraphiteActionLabelStyle: LabelStyle {
    /// The symbol alone; the title stays the button's accessibility label.
    var iconOnly = false

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.icon.font(.system(size: 14, weight: .light))
            if !iconOnly { configuration.title }
        }
    }
}

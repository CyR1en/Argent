import ArgentRoll
import SwiftUI

/// The strip across the window's top, one centre line: the window's buttons with "Argent" pinned
/// beside them, what the workspace shows set into the centre as a window's title is
/// (`ContextTitle`), and at the trailing end the view's actions, ending on the workspace's content
/// edge as the docks below do; over the inspector the actions keep to the window's end. Without a
/// roll in the workspace (Open roll, Settings) it holds "Argent" alone. Its empty room moves the
/// window. A card under review has its own (`ImportTopBar`).
struct TitleStrip: View {
    /// The dock under the sheet says whether Auto is ready, so the title need not.
    var dockShowsAuto = false
    /// The stock being made, while the Stock Builder has the workspace: the strip then says so, and holds no action.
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
                WorkspaceTopBar(dockShowsAuto: dockShowsAuto)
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

/// "Argent", beside the window's buttons on every page.
struct Wordmark: View {
    var body: some View {
        Text("Argent")
            .font(Graphite.Typeface.wordmark)
            .foregroundStyle(Graphite.shellText)
            .accessibilityAddTraits(.isHeader)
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
/// view's actions: Open frame (or Compare in the frame view), Adjust and a way into Develop.
/// The Develop page has none there: its one action is the button at the foot of
/// its panel (`DevelopPageButton`).
struct WorkspaceTopBar: View {
    typealias Context = (title: String, subtitle: String, shortSubtitle: String?, detail: String, badge: String?)

    /// The dock under the sheet says whether Auto is ready, so the title need not.
    var dockShowsAuto = false
    @Environment(RollModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(AgentState.self) private var agents: AgentState?

    var body: some View {
        let context = Self.context(model, dockShowsAuto: dockShowsAuto)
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
                    RollActionButton(compact: compact)
                    AdjustTitleButton(compact: compact)
                    DevelopTitleButton()
                }
                .fixedSize()
            } else if AgentTitleButton.isVisible(in: agents) {
                AgentTitleButton(compact: compact)
                    .fixedSize()
            }
        }
        // The action's glass takes its next title's width, and the title's lines move to their new middle with it.
        .animation(reduceMotion ? nil : Graphite.Motion.reshape, value: model.isFrameOpen)
    }

    /// The title's lines: the roll's name, over how many of its frames show and, unless the dock
    /// under the sheet says it (`dockShowsAuto`), whether Auto is ready; in the frame view, where
    /// the frame is among those shown, its file name, "Neutral RAW" while the neutral raw shows, whether the frame was not developed, is edited or has its
    /// own Rated at or Lab balance, and whether it is flagged. The whole line
    /// (`RollHeading.subtitle`, with the exposure) is its detail, for the help tag and VoiceOver.
    static func context(_ model: RollModel, dockShowsAuto: Bool = false) -> Context {
        guard let roll = model.roll else { return ("Argent", "", nil, "", nil) }
        let (count, detail) = RollHeading.summary(model)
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
            // Narrow, the frame's name and state keep their room before its place in the roll does.
            return (roll.name, parts.joined(separator: " · "), parts.dropFirst().joined(separator: " · "),
                    "\(frame.name), \(detail)", nil)
        }
        var parts = [count]
        if !dockShowsAuto, let auto = AutoStatusLabel.text(model) { parts.append(auto) }
        return (roll.name, parts.joined(separator: " · "), nil, detail, nil)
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

/// The first action in the title strip: on the contact sheet Open frame, the selected frame at the size of the
/// window; in the frame view Compare, the split comparison of the neutral raw and film, which without stocks has no film
/// and no neutral raw to set beside it. One button for both, so its glass keeps its place between the two views and
/// takes the next title's width, while the titles give way to each other (`ReshapingTitle`).
private struct RollActionButton: View {
    /// The symbol alone, in a narrow workspace.
    var compact = false
    @Environment(RollModel.self) private var model

    var body: some View {
        let compares = model.isFrameOpen
        Button {
            if compares { model.isSplitComparing.toggle() } else { model.showFrame() }
        } label: {
            Label {
                ReshapingTitle(text: compares ? "Compare" : "Open frame")
            } icon: {
                Image(systemName: compares ? "rectangle.split.2x1" : "arrow.up.left.and.arrow.down.right")
            }
            .labelStyle(GraphiteActionLabelStyle(iconOnly: compact))
            .foregroundStyle(Graphite.shellText)
        }
        .buttonStyle(.graphite(compact ? .icon : .secondary, isOn: compares && model.isSplitComparing))
        .disabled(compares ? model.films == nil : !model.canOpenFrame)
        .help(compares ? "Compare the neutral RAW and film side by side, split by a divider you drag. Shift-Command-C. Hold Space for the whole neutral RAW."
              : "Open the selected frame. Return or Command-Down Arrow.")
        .accessibilityLabel(compares ? "Split compare" : "Open frame")
        .accessibilityValue(compares ? (model.isSplitComparing ? "On" : "Off") : "")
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

/// Whether the roll's Auto has settled: "Auto ready", or "Balancing roll…" with a spinner while the
/// frames are measured and the roll decides; nothing before a roll or without stocks.
struct AutoStatusLabel: View {
    @Environment(RollModel.self) private var model

    var body: some View {
        if let text = Self.text(model) {
            StatusLabel(symbol: "checkmark.circle", text: text, isBusy: model.isBalancing && !model.isDeveloping)
                .help(model.isBalanced ? "Auto has measured every frame and settled the roll's exposure and lab balance."
                      : "Auto is measuring the frames and balancing the roll.")
                // Shown in a dock, so the title strip leaves it out.
                .preference(key: ShowsAutoStatus.self, value: true)
        }
    }

    static func text(_ model: RollModel) -> String? {
        guard model.roll != nil, model.films != nil else { return nil }
        if model.isBalanced { return "Auto ready" }
        if model.isBalancing { return "Balancing roll…" }
        return nil
    }
}

/// Whether a dock shows `AutoStatusLabel`: the docks drop it first when short of room, and the
/// title strip says it only then, so the state is said once.
struct ShowsAutoStatus: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

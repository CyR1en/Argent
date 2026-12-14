import AppKit
import ArgentCore
import ArgentRoll
import SwiftUI

/// Frame-only refinements in the Adjust panel beside the workspace: a spine of focuses down its leading edge (`AdjustSpine`),
/// and beside it the one page that is open. The page has the focus's name at its head with the save line, the histogram
/// where the focus changes the whole picture's tones and colours, its controls, and at its foot what every focus shares:
/// the starting point, Compare and Reset (`AdjustFooter`). Edits, the spine's last item, lists what the frame holds of its
/// own in place of a focus (`AdjustEditsView`).
///
/// One kind of work shows at a time. Until 2026-12-07 the panel was six sections folded under one another beneath a filter,
/// and a frame's Light, its masks and its crop were all a scroll apart in one column.
struct ManualAdjustmentsView: View {
    let frame: Frame
    @Environment(RollModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lens: (file: LensFile, hasProfile: Bool)?
    @State private var isCompact = false
    /// The page is scrolled under its head, which then has an edge.
    @State private var isScrolled = false

    var body: some View {
        let panel = RoundedRectangle(cornerRadius: Graphite.Metric.workspaceRadius, style: .continuous)
        let navigation = model.inspectorNavigation, page = navigation.page
        HStack(spacing: 0) {
            AdjustSpine(frame: frame)
            VStack(spacing: 0) {
                head(page)
                // One page at a time: the next comes in from the side of the spine its focus is on, and the last leaves at once.
                ZStack {
                    pageContent(page, destination: navigation.destination)
                        .id(page)
                        .transition(reduceMotion ? .identity : .asymmetric(insertion: .modifier(active: PageEntry(shift: CGFloat(navigation.travel) * 7, opacity: 0),
                                                                                              identity: PageEntry(shift: 0, opacity: 1)),
                                                                           removal: .identity))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(reduceMotion ? nil : Graphite.Motion.ease(0.26), value: page)
                AdjustFooter(frame: frame)
            }
            .frame(width: Graphite.Metric.adjustPanelWidth - Graphite.Metric.adjustSpine)
            // The histogram goes and comes with the focus, and the page under it takes the room.
            .animation(reduceMotion ? nil : Graphite.Motion.settle, value: Self.showsHistogram(page))
        }
        .onGeometryChange(for: Bool.self) { $0.size.height < 680 } action: { isCompact = $0 }
        .environment(\.isCompactAdjustInspector, isCompact)
        .contentShape(Rectangle())
        .contextMenu(entries: { InspectorMenus.ground(of: model.openAdjustSection, frame: frame, model: model) })
        .frame(width: Graphite.Metric.adjustPanelWidth)
        .background {
            panel.fill(Graphite.chrome)
                .overlay { panel.fill(Graphite.ink(Graphite.isDark ? 0.034 : 0.014)) }
        }
        .clipShape(panel)
        .contentShape(panel)
        .background {
            // Kept off the workspace across the gutter, where a zoomed frame can run to its edge.
            WorkspaceShadow(cornerRadius: Graphite.Metric.workspaceRadius, isDark: Graphite.isDark, fill: Graphite.chrome,
                            sparedLeadingGap: Graphite.Metric.inspectorGutter)
        }
        .overlay {
            if contrast == .increased {
                panel.strokeBorder(Graphite.strongBorder, lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .environment(\.isOnGlass, true)
        // No focus ring on anything in the panel, the system's included: its controls show no focus indicator (the owner,
        // 2026-12-07). The keyboard still reaches them; a slider, the curve graph and the mask list draw none of their own.
        .focusEffectDisabled()
        .foregroundStyle(Graphite.text)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Adjustments for this frame")
        .task(id: FrameSourceRequest(frame: frame.url, source: model.sourceStamp(for: frame))) {
            await model.prepareManualAdjustments(for: frame)
        }
        .task(id: FrameSourceRequest(frame: frame.url, source: model.sourceStamp(for: frame))) {
            lens = nil
            guard let file = await model.films?.lensFile(for: frame), !Task.isCancelled else { return }
            let hasProfile = if case .file = LensResolver.availability(file).distortion { true } else { false }
            lens = (file, hasProfile)
        }
        .onChange(of: page) { _, _ in isScrolled = false }
        .onDisappear { model.isComparingAuto = false; model.lightClipping = nil; model.histogramZone = nil }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { model.isComparingAuto = false; model.lightClipping = nil }
        }
    }

    /// Whether `page`'s head has the histogram (`AdjustInspectorTab.showsHistogram`); never Edits'.
    static func showsHistogram(_ page: AdjustInspectorPage) -> Bool {
        if case .focus(let tab) = page { tab.showsHistogram } else { false }
    }

    /// The page's name, the save line and Close; under them a merged frame's own line, then the histogram on the focuses
    /// that have it. On Light it is also a control, each tonal range dragged for its slider (`InspectorHistogram`).
    private func head(_ page: AdjustInspectorPage) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: Graphite.Metric.s) {
                Text(verbatim: page.title)
                    .font(Graphite.Typeface.panelTitle)
                    .lineLimit(1)
                    .fixedSize()
                    .contentTransition(.opacity)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: Graphite.Metric.s)
                AdjustSaveLine(frame: frame)
                CloseButton(help: "Close Adjust") { model.isAdjustmentsShown = false }
                    .padding(.trailing, -6)
            }
            .frame(height: 24)
            AdjustMergedFrom(frame: frame)
            if Self.showsHistogram(page) {
                InspectorHistogram(frame: frame, compact: isCompact, controlsLight: page == .focus(.light))
                    .padding(.top, isCompact ? 7 : 11)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, Graphite.Metric.adjustPadding)
        .padding(.top, isCompact ? 9 : 14)
        .padding(.bottom, Self.showsHistogram(page) ? 0 : 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) {
            Graphite.hairline.frame(height: 1).offset(y: isCompact ? 7 : 11)
                .opacity(isScrolled ? 1 : 0)
                .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isScrolled)
                .accessibilityHidden(true)
        }
        .zIndex(1)
    }

    /// The page, scrolling under the head where it is longer than the panel: what the frame waits for or has to say, then
    /// the focus's controls or Edits. A jump from Edits brings what it was for into view.
    @ViewBuilder private func pageContent(_ page: AdjustInspectorPage, destination: InspectorDestination?) -> some View {
        let scroll = ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    AdjustNotices(frame: frame)
                    switch page {
                    case .focus(let tab): editor(for: tab, destination: destination)
                    case .edits: AdjustEditsView(frame: frame)
                    }
                }
                .padding(.horizontal, Graphite.Metric.adjustPadding)
                .padding(.top, isCompact ? 10 : 14)
                .padding(.bottom, page == .focus(.crop) ? Graphite.Metric.xs : 18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.automatic)
            .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top > 1 } action: { _, scrolled in
                isScrolled = scrolled
            }
            .onChange(of: destination, initial: true) { _, destination in
                guard let destination else { return }
                if let removal = destination.removal {
                    reader.scrollTo(removal, anchor: .center)
                } else if case .mask = destination {
                    reader.scrollTo(destination, anchor: .top)
                } else {
                    reader.scrollTo(destination, anchor: .center)
                }
            }
        }
        if page == .focus(.crop) {
            scroll.modifier(CropPageActions(frame: frame)).id(frame.url)
        } else {
            scroll
        }
    }

    @ViewBuilder private func editor(for section: AdjustInspectorTab, destination: InspectorDestination?) -> some View {
        switch section {
        case .light, .color, .detail: SliderPage(frame: frame, tab: section)
        case .curve:
            CurveEditorView(frame: frame, requestedChannel: destination?.channel).id(frame.url)
        case .masks: MasksInspector(frame: frame)
        case .lens: LensAdjustmentsView(frame: frame, file: lens?.file)
        case .remove: RemoveInspector(frame: frame, initialRemoval: destination?.removal)
        case .crop: CropTransformView(frame: frame)
        }
    }
}

extension EnvironmentValues {
    /// The Adjust panel is short: its head and its histogram take less of it.
    @Entry var isCompactAdjustInspector = false
}

/// A page coming in: a few points from the side its focus is on, and out of nothing.
private struct PageEntry: ViewModifier {
    let shift: CGFloat
    let opacity: Double

    func body(content: Content) -> some View {
        content.offset(y: shift).opacity(opacity)
    }
}

// MARK: - A row a jump was for

/// A row that a click on a line of Edits was for (`RollModel.revealInspectorEdit`): it is what its page scrolls to, and it
/// says so once, with a light that fades.
private struct RevealedEdit: ViewModifier {
    let destination: InspectorDestination
    @Environment(RollModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var light = 0.0

    func body(content: Content) -> some View {
        let isWanted = model.inspectorNavigation.destination == destination
        content
            .background {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Graphite.ink(0.1))
                    .padding(-6)
                    .opacity(light)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .id(destination)
            .onChange(of: isWanted, initial: true) { _, wanted in
                guard wanted else { return }
                light = 1
                withAnimation(.easeOut(duration: reduceMotion ? 0.01 : 0.7).delay(reduceMotion ? 1 : 0.3)) { light = 0 }
            }
    }
}

extension View {
    /// Marks the row a jump to `destination` is for.
    func revealsEdit(_ destination: InspectorDestination) -> some View {
        modifier(RevealedEdit(destination: destination))
    }
}

// MARK: - The head's leaves

/// Edits save themselves (docs/manual-development.md, "Autosave"); the line beside the heading says where they stand. A
/// failure is said here in two words, and in full with its Retry among the notices under the heading.
private struct AdjustSaveLine: View {
    let frame: Frame
    @Environment(RollModel.self) private var model

    var body: some View {
        let status = model.adjustSaveStatus(for: frame)
        if case .failed(let message) = status {
            StatusLabel(symbol: "exclamationmark.triangle", text: "Not saved", isCompact: true)
                .help(message)
        } else {
            // One line for the three, so the spinner gives way to the check in place, which is drawn on as the save ends.
            let isSaving = status == .saving, isSaved = status == .saved
            StatusLabel(symbol: isSaved || isSaving ? "checkmark" : "circle",
                        text: isSaving ? "Saving…" : isSaved ? "Saved" : "No adjustments", isBusy: isSaving, isCompact: true)
                .help(isSaving ? "Saving adjustments"
                      : isSaved ? "This frame's adjustments are saved. They save automatically as you make them."
                      : "This frame shows \(model.startingPoint(for: frame) == .original ? "the Original" : "Auto") as it is. Adjustments save automatically as you make them.")
        }
    }
}

/// What keeps the frame from being refined, or what has changed under its pin: an issue and its
/// action, preparation, Auto having moved on, or a save that failed, with its Retry. Above the page's controls, on a light
/// ground of their own, and nothing at all while there is nothing to say. The Masks page says what it waits for under its
/// tiles, which are what is waiting.
private struct AdjustNotices: View {
    let frame: Frame
    @Environment(RollModel.self) private var model
    @State private var isRetryingPreparation = false

    var body: some View {
        let issue = model.manualIssue(for: frame)
        let preparing = issue == nil && model.openAdjustSection != .masks ? model.adjustPreparation(for: frame) : nil
        let hasUpdatedAuto = model.hasUpdatedAuto(frame)
        let failure: String? = if case .failed(let message) = model.adjustSaveStatus(for: frame) { message } else { nil }
        if issue != nil || preparing != nil || hasUpdatedAuto || failure != nil {
            VStack(alignment: .leading, spacing: Graphite.Metric.s) {
                if let issue {
                    issueView(issue)
                } else if let preparing {
                    StatusLabel(symbol: "hourglass", text: preparing, isBusy: true, isCompact: true)
                }
                if hasUpdatedAuto {
                    line("arrow.triangle.2.circlepath", "Auto has updated. Reset to Current Auto rejoins it.")
                        .help("The current automatic result differs from this frame’s pinned starting point. Reset to Current Auto rejoins current Auto.")
                }
                if let failure {
                    line("exclamationmark.triangle", failure, color: Graphite.text)
                    Button("Retry") { model.retryManualSave() }
                        .help("Retry saving the adjustments that could not be saved")
                }
            }
            .buttonStyle(.graphite(.secondary, size: .small))
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: Graphite.Metric.actionRadius, style: .continuous).fill(Graphite.ink(0.05)))
            .padding(.bottom, Graphite.Metric.m)
            .accessibilityElement(children: .contain)
        }
    }

    private func line(_ symbol: String, _ text: String, color: Color = Graphite.secondaryText) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 11))
                .accessibilityHidden(true)
            Text(verbatim: text)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(Graphite.Typeface.small)
        .foregroundStyle(color)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func issueView(_ issue: String) -> some View {
        line("exclamationmark.triangle", issue)
        if model.manualPreparationErrors[frame.url] != nil {
            Button("Retry") {
                isRetryingPreparation = true
                Task {
                    await model.prepareManualAdjustments(for: frame)
                    isRetryingPreparation = false
                }
            }
            .disabled(isRetryingPreparation || model.isScanning || model.isQuitting || model.isRestoringManual)
            .help("Retry reading this RAW to prepare its automatic starting point and adjustments")
        } else if model.manualIssueRequiresReapply(for: frame) {
            Button("Reapply Adjustments") { model.reapplyManualAdjustments(for: frame) }
                .help("Attach the saved adjustment values to this replacement RAW using its current automatic result")
        } else if model.hasManualAdjustments(frame) {
            Button("Update Automatic Baseline") { model.updateAutomaticBaseline(for: frame) }
                .help(model.startingPoint(for: frame) == .original
                      ? "Keep the adjustment values and take the Original starting point again with the current rendering versions"
                      : "Keep the adjustment values and use the current automatic result and rendering versions as their starting point")
        }
    }
}

// MARK: - Light, Color and Detail

extension AdjustInspectorTab {
    /// The focus's sliders as its page lays them out: each inner list a pair, or a run, read together, with more room
    /// between two of them. Exposure and Contrast stand alone; the tones go by their ends.
    var sliderRuns: [[ManualAdjustments.Slider]] {
        switch self {
        case .light: [[.light(.exposure)], [.light(.contrast)], [.light(.highlights), .light(.shadows)], [.light(.whites), .light(.blacks)]]
        case .color: [PrintBalance.Control.allCases.map(ManualAdjustments.Slider.balance), Self.colorPresence.map(ManualAdjustments.Slider.presence)]
        case .detail: [Self.detailPresence.map(ManualAdjustments.Slider.presence)]
        case .curve, .masks, .remove, .crop, .lens: []
        }
    }

    /// `sliderRuns` on a frame's stock. A black-and-white stock has no balance to turn, so Color's balance is left out on one,
    /// unless the frame keeps a balance from a colour stock (`keepsBalance`): Edits lists it, and its line leads here.
    func sliderRuns(monochrome: Bool, keepsBalance: Bool) -> [[ManualAdjustments.Slider]] {
        sliderRuns.filter { run in !monochrome || keepsBalance || !run.contains(where: Self.isBalance) }
    }

    static func isBalance(_ slider: ManualAdjustments.Slider) -> Bool {
        if case .balance = slider { true } else { false }
    }
}

/// Light's, Color's or Detail's page: the focus's sliders and nothing else, in the runs they are read in
/// (`AdjustInspectorTab.sliderRuns`). Light opens on Exposure, on a card of its own with its scale of stops under it. A
/// black-and-white stock has no balance to turn, so Color is then Vibrance and Saturation alone; a balance the frame keeps
/// from a colour stock still shows, stilled, over a line that says it does nothing here, so Edits' line for it has a row to
/// lead to. Reset Balance and Edits clear it.
private struct SliderPage: View {
    let frame: Frame
    let tab: AdjustInspectorTab
    @Environment(RollModel.self) private var model

    var body: some View {
        let isMonochrome = model.stock(for: frame)?.monochrome != nil
        let runs = tab.sliderRuns(monochrome: isMonochrome, keepsBalance: !model.manualAdjustments(for: frame).balance.isNeutral)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(runs.enumerated()), id: \.offset) { index, run in
                let isDormant = isMonochrome && run.contains(where: AdjustInspectorTab.isBalance)
                VStack(spacing: AdjustRowMetric.rowSpacing) {
                    ForEach(run, id: \.self) { slider in
                        LightAdjustmentRow(frame: frame, slider: slider)
                    }
                    if isDormant {
                        Text("No effect on a black-and-white stock")
                            .font(Graphite.Typeface.caption)
                            .foregroundStyle(Graphite.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .disabled(isDormant)
                // Exposure's card has more room under it than a pair has.
                .padding(.top, index == 0 ? 0 : runs[index - 1] == [.light(.exposure)] ? AdjustRowMetric.cardSpacing : AdjustRowMetric.pairSpacing)
            }
        }
        .disabled(!model.canAdjust(frame))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(tab.title) adjustments for this frame")
    }
}

// MARK: - The foot

/// What every focus shares, on one line at the panel's foot: where the frame starts from, a quiet menu at its leading end;
/// Compare, held, to see the frame as it starts; and Reset, a menu under one glyph: the open focus's own resets, then the
/// return to the starting point (`InspectorMenus.resetMenu`). Nothing waits behind Option.
///
/// The three share the column's 244 points at either starting point, From Original being the longer
/// (`AdjustInspectorStateTests` holds the fit): so Compare has no symbol and does not name what it compares to, which the
/// menu beside it says, and Reset is its glyph.
struct AdjustFooter: View {
    let frame: Frame
    @Environment(RollModel.self) private var model

    private var origin: AutomaticBaseline.Origin { model.startingPoint(for: frame) }
    private var isFromOriginal: Bool { origin == .original }

    private var canCompare: Bool {
        model.hasManualAdjustments(frame) && model.canAdjust(frame) && model.isAutoComparisonReady
    }

    var body: some View {
        HStack(spacing: Graphite.Metric.s) {
            AdjustStartingPoint(frame: frame)
                // Its words begin where the page's do: the face's own padding stands outside the column.
                .padding(.leading, -AdjustStartingPoint.inset)
            Spacer(minLength: 0)
            compareButton
            Menu {
                MenuEntries(make: { InspectorMenus.resetMenu(of: model.openAdjustSection, frame: frame, model: model) })
            } label: {
                InspectorGlyphMenuFace(symbol: "arrow.counterclockwise")
            }
            .graphiteMenu()
            .help("Reset this focus, or return the frame to its starting point")
            .accessibilityLabel("Reset")
        }
        .padding(.horizontal, Graphite.Metric.adjustPadding)
        .frame(height: Graphite.Metric.adjustFoot)
        .overlay(alignment: .top) { Graphite.ink(0.08).frame(height: 1).accessibilityHidden(true) }
    }

    private var compareButton: some View {
        Button {
            // VoiceOver and a keyboard activation can toggle the comparison; the pointer
            // gesture below shows it only while held, including cancellation on release.
            model.isComparingAuto.toggle()
        } label: {
            Text("Compare")
                .font(Graphite.Typeface.label)
                .lineLimit(1)
                .fixedSize()
        }
        .buttonStyle(.graphite(.secondary, size: .small, isOn: model.isComparingAuto))
        .disabled(!canCompare)
        .highPriorityGesture(DragGesture(minimumDistance: 0)
            .onChanged { _ in model.isComparingAuto = true }
            .onEnded { _ in model.isComparingAuto = false },
            including: canCompare ? .all : .none)
        .help(isFromOriginal ? "Hold to show the Original starting point without the adjustments, with the current stock and roll controls. Hold Space to compare with neutral RAW instead."
              : "Hold to show the pinned automatic starting point without the adjustments, with the current stock and roll controls. Hold Space to compare with neutral RAW instead.")
        .accessibilityLabel(AdjustActionText.compare(from: origin))
        .accessibilityValue(model.isComparingAuto ? (isFromOriginal ? "Showing Original" : "Showing Auto") : "Showing adjusted frame")
        .accessibilityHint(isFromOriginal ? "Activate to toggle the Original starting point" : "Activate to toggle the pinned automatic starting point")
    }
}

/// Where the frame's edits start: Auto, or the Original, the frame as shot at its Rated at through
/// the film, with none of Auto's corrections. Choosing the other clears every adjustment the frame holds in one
/// undo step (docs/manual-development.md, "Starting from Original"), so it is a menu and not a switch a stray click can
/// throw: the menu says what the choice costs before it is made. Only the choice not made can be made, so the menu is
/// disabled, as the sliders are, when that one cannot.
///
/// It is said once, quietly, at the foot's leading end: "From Auto", words until the pointer is on them. It had a line of
/// its own under the panel's title until 2026-12-07, for something chosen once a frame at most.
private struct AdjustStartingPoint: View {
    let frame: Frame
    @Environment(RollModel.self) private var model
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    /// The face's padding before its first word.
    static let inset: CGFloat = 7

    var body: some View {
        let isFromOriginal = model.startingPoint(for: frame) == .original
        let canChange = model.canChangeStartingPoint(frame)
        let shape = RoundedRectangle(cornerRadius: Graphite.Metric.segmentRadius, style: .continuous)
        Menu {
            MenuEntries(make: { InspectorMenus.startingPoint(frame, model: model) })
        } label: {
            HStack(spacing: 4) {
                Text("From")
                    .foregroundStyle(Graphite.secondaryText)
                Text(verbatim: isFromOriginal ? "Original" : "Auto")
                    .foregroundStyle(Graphite.text)
                    .contentTransition(.opacity)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(Graphite.secondaryText)
                    .accessibilityHidden(true)
            }
            .font(Graphite.Typeface.small)
            .lineLimit(1)
            .fixedSize()
            .padding(.leading, Self.inset)
            .padding(.trailing, 6)
            .frame(height: 24)
            .background(shape.fill(Graphite.ink(isHovered && canChange ? 0.08 : 0)))
            .contentShape(shape)
            .opacity(canChange ? 1 : 0.42)
        }
        .graphiteMenu()
        .disabled(!canChange)
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isHovered)
        .help(isFromOriginal ? "This frame starts from the Original: as shot at its Rated at, with the film and none of Auto's corrections."
              : "This frame starts from Auto's exposure and lab filtration.")
        .accessibilityLabel("This frame starts from")
        .accessibilityValue(isFromOriginal ? "Original" : "Auto")
    }
}

enum ManualAdjustmentNumberInput {
    enum Result: Equatable { case value(Float), invalid, superseded }

    static func resolve(_ text: String, control: ManualAdjustments.Control,
                        startingAt: ManualAdjustments?, current: ManualAdjustments,
                        locale: Locale = .current) -> Result {
        resolve(text, spec: .light(control), startingAt: startingAt, current: current, locale: locale)
    }

    /// `startingAt` is the row's snapshot when the entry began, `current` the snapshot now.
    static func resolve<Snapshot: Equatable>(_ text: String, spec: AdjustmentSliderSpec,
                                             startingAt: Snapshot?, current: Snapshot,
                                             locale: Locale = .current) -> Result {
        // A field may still own focus when Reset, Undo or a source refresh replaces its edit.
        // Even an unchanged control belongs to the old entry if another adjustment changed.
        guard let startingAt, startingAt == current else { return .superseded }
        guard let parsed = parse(text, locale: locale), spec.range.contains(parsed) else { return .invalid }
        return .value(spec.snapped(parsed))
    }

    /// An untouched field has no edit to apply, even if the display rounds the stored value.
    static func resolve<Snapshot: Equatable>(_ text: String, spec: AdjustmentSliderSpec,
                                             entry: (snapshot: Snapshot, wasEdited: Bool)?, current: Snapshot,
                                             locale: Locale = .current) -> Result? {
        if let entry, !entry.wasEdited, entry.snapshot == current { return nil }
        return resolve(text, spec: spec, startingAt: entry?.snapshot, current: current, locale: locale)
    }

    /// Normalize the locale's signs, which may include direction marks, and decimal digits for Swift's float parser.
    static func parse(_ text: String, locale: Locale = .current) -> Float? {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        let symbols = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: formatter.plusSign ?? "+", with: "+")
            .replacingOccurrences(of: formatter.minusSign ?? "-", with: "-")
            .replacingOccurrences(of: locale.decimalSeparator ?? ".", with: ".")
        let normalized = symbols.unicodeScalars.map { scalar in
            if scalar.properties.numericType == .decimal, let digit = scalar.properties.numericValue {
                return String(Int(digit))
            }
            return String(scalar)
        }.joined()
        // The float parser can stop at a NUL even if the field contains more text.
        guard !normalized.utf8.contains(0), let parsed = Float(normalized), parsed.isFinite else { return nil }
        return parsed
    }
}

/// SwiftUI writes the text binding on focus and submit. The field editor reports actual edits, including replacements with the same text.
private struct NumberEntryEditObserver: NSViewRepresentable {
    let onEdit: () -> Void

    func makeNSView(context: Context) -> Observer {
        let view = Observer()
        NotificationCenter.default.addObserver(view, selector: #selector(Observer.textDidChange(_:)),
                                               name: NSControl.textDidChangeNotification, object: nil)
        return view
    }

    func updateNSView(_ view: Observer, context: Context) { view.onEdit = onEdit }

    static func dismantleNSView(_ view: Observer, coordinator: ()) {
        NotificationCenter.default.removeObserver(view)
    }

    final class Observer: NSView {
        var onEdit: (() -> Void)?

        @objc func textDidChange(_ notification: Notification) {
            guard let window, let field = notification.object as? NSTextField, field.window === window,
                  let editor = field.currentEditor(), editor === window.firstResponder else { return }
            onEdit?()
        }
    }
}

/// The sizes of an inspector row: its name and its value on one line, and its track under them, running the column's width.
/// Beside its name, as the row was until 2026-11-17, a track had what the name's column and the value's left it, 106 of the
/// column's 240 points; under them it has all of the column (`Graphite.Metric.adjustColumn`), and so more than twice the
/// travel for the same hand, at the row's old pitch of 40 points (the line, the track and the room between two rows).
enum AdjustRowMetric {
    /// The row's first line, its name and its value.
    static let line: CGFloat = 18
    /// The track under it: the knob's 11 points and the ruler under the track.
    static let track: CGFloat = 16
    /// Between a row's name and its reset arrow, and the arrow's own width.
    static let nameGap: CGFloat = 1
    static let resetArrow: CGFloat = 12
    /// Wide enough for the longest value any row shows ("+5.00", 36.2 pt in the row's digits) inside the field's 4 pt padding a side: at 42 a
    /// two-decimal Exposure was truncated to "+0....".
    static let value: CGFloat = 46
    /// The least room between a name's reset arrow and the value.
    static let spacing: CGFloat = 6
    /// A range's two values, each wide enough for "100" inside the field's padding, and "to" between them.
    static let rangeValue: CGFloat = 34
    static let rangeWord: CGFloat = 16
    /// Between two rows; between two pairs of a tab's rows, which reads them as pairs; and over a group's heading.
    static let rowSpacing: CGFloat = 6
    static let pairSpacing: CGFloat = 14
    static let sectionSpacing: CGFloat = 16
    /// Under Exposure's card, which is a thing of its own over Light's rows.
    static let cardSpacing: CGFloat = 20
    /// From Straighten's card's edges to its words; its dial runs edge to edge.
    static let dialInset: CGFloat = 12
}

/// A value at the end of an inspector row: plain text until hovered or focused, then a field on a fill, with no ring round it.
struct AdjustValueFieldStyle: ViewModifier {
    var isFocused: Bool
    var isHovered: Bool
    var isZero: Bool

    /// Whether the field draws its own text. A row whose value is drawn over it as text (`AdjustValueTextStyle`) leaves it clear
    /// until the field takes the keyboard.
    var showsText = true
    var width = AdjustRowMetric.value
    var font = Graphite.Typeface.number
    var height = AdjustRowMetric.line

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        content
            .textFieldStyle(.plain)
            .font(font)
            .multilineTextAlignment(.trailing)
            .foregroundStyle(!showsText ? AnyShapeStyle(Color.clear) : AnyShapeStyle(isZero && !isFocused ? Graphite.tertiaryText : Graphite.text))
            .padding(.horizontal, 4)
            .frame(height: height)
            .background(shape.fill(isFocused ? Graphite.control : isHovered ? Graphite.hoverFill : .clear))
            .frame(width: width)
    }
}

/// The value as `AdjustValueFieldStyle` draws its field's text, for a value shown as text over the field.
struct AdjustValueTextStyle: ViewModifier {
    var isZero: Bool
    var font = Graphite.Typeface.number

    func body(content: Content) -> some View {
        content
            .font(font)
            // A value at its default steps back, so the ones that moved are what a column of numbers shows.
            .foregroundStyle(isZero ? Graphite.tertiaryText : Graphite.text)
            .lineLimit(1)
            .padding(.horizontal, 4)
    }
}

/// Which of the values that come to a row from elsewhere its knob glides to and its number counts to: one that comes by
/// itself, a reset, an undo or a paste, which is seen to move them. A gradient's handle dragged on the photograph sends
/// its rows a run of values, each within `Graphite.Motion.runGap` of the last, and those are shown as they come: gliding
/// and counting to each, the rows trailed the handle and drew at every display frame beside the photograph, which lost a
/// fifth of the drag's refreshes (measured, Roll workflow section 24).
@MainActor
final class ValueArrivals {
    private var last: (value: Float, glides: Bool)?
    private var lastFromElsewhere: CFTimeInterval?
    private let now: () -> CFTimeInterval

    /// `now` is the clock, in seconds; a test gives its own.
    init(now: @escaping () -> CFTimeInterval = CACurrentMediaTime) {
        self.now = now
    }

    /// Whether the row glides and counts to `value`: it came from elsewhere, not from the row's own slider or scrub
    /// (`isOwn`), by itself and not as one of a run, and is not the first the row shows. Asked again about the same
    /// value it answers the same, so the row may ask each time it is drawn.
    func glides(to value: Float, isOwn: Bool) -> Bool {
        if let last, last.value == value { return last.glides }
        var glides = false
        if !isOwn {
            let time = now()
            let isInRun = lastFromElsewhere.map { time - $0 < Graphite.Motion.runGap } ?? false
            lastFromElsewhere = time
            glides = last != nil && !isInRun
        }
        last = (value, glides)
        return glides
    }
}

/// One of the whole picture's sliders, on Light's, Color's or Detail's page: the row below, bound to the frame's own values. Its
/// gesture's steps go to the print alone, the edit taking them once as it ends (`RollModel.moveLight`), as a mask's rows do; the
/// row shows its own steps meanwhile. A Color or a Detail row's menu also offers its page's reset, which has no button.
struct LightAdjustmentRow: View {
    let frame: Frame
    let slider: ManualAdjustments.Slider
    @Environment(RollModel.self) private var model

    var body: some View {
        let gesture = model.lightGestureGeneration
        ManualAdjustmentRow(spec: .light(slider), help: slider.adjustmentHelp,
                            value: Binding(get: { model.manualAdjustments(for: frame).value(for: slider) },
                                           // A step the slider queued before the model replaced its gesture, landing before the row
                                           // is drawn again with the new one, is the old gesture's.
                                           set: { if model.lightGestureGeneration == gesture { model.moveLight(slider, to: $0, for: frame) } }),
                            snapshot: model.manualAdjustments(for: frame),
                            gesture: gesture,
                            beginGesture: { model.beginLightAdjusting(for: frame) },
                            endGesture: { model.endLightAdjusting(for: frame) },
                            groupReset: groupReset,
                            layout: slider == .light(.exposure) ? .exposure : .row,
                            onSliderWriteQueued: { model.queuedLightSliderWrite = (frame.url, gesture, $0) })
            // One of Light's six lights its tonal range on the histogram while the pointer is over its row. The row does not
            // read the zone, so lighting it runs the histogram alone.
            .onHover { isOver in
                guard case .light(let control) = slider else { return }
                if isOver {
                    model.histogramZone = control
                } else if model.histogramZone == control {
                    model.histogramZone = nil
                }
            }
            .revealsEdit(.slider(slider))
    }

    private var groupReset: (@MainActor () -> MenuEntry)? {
        switch AdjustInspectorTab.focus(of: slider) {
        case .color: return { [model, frame] in InspectorMenus.resetColor(frame, model: model) }
        case .detail: return { [model, frame] in InspectorMenus.resetDetail(frame, model: model) }
        default: return nil
        }
    }
}

/// A panel's request that its rows take what is still being typed in them, before it reads the values they are part of. A row
/// writes a typed value when its field gives up the keyboard, which a press of the panel's own button or its key does not make
/// it do: the Stock Builder's Save would compile the recipe as it was before the number was typed. The panel counts its requests
/// here; at each, the row whose field has the keyboard commits its text in the same update, so what the panel starts once that
/// update is over (a `task` on the count) reads the value. A text the row cannot take stays in its field with the row's own
/// message, and `rejected` says so, so the panel does not go on as if it had been taken.
struct ValueEntryCommit: Sendable {
    var requests = 0
    var rejected: (@MainActor @Sendable () -> Void)?
}

extension EnvironmentValues {
    /// No requests, and no one to tell: a row in the Adjust inspector, whose values are written as they change.
    @Entry var valueEntryCommit = ValueEntryCommit()
}

/// How an inspector slider's row is laid out.
enum ManualAdjustmentRowLayout: Equatable, Sendable {
    /// Its name and its value on a line, its track under them.
    case row, exposure
    /// Straighten, on the card Crop's page draws round it (`CropTransformView`): its name and its angle on a line, inset as
    /// the card's own words are, and under them its dial, which runs the card's whole width so the tape fades into both edges.
    case dial
    /// One end of a range, laid with the other over a name and a track that their row draws (`LensHueRow`): no name of its
    /// own, and on the track its knob alone. The low end's value stands before the high end's, which comes last on the line
    /// after "to".
    case rangeLow, rangeHigh
}

/// A whole row answers the pointer where it has nothing drawn, so its hover holds between its name and its value. A range's
/// end does not: it lies over the other end and their name, which must be reached through where it is empty.
private struct RowHitShape: ViewModifier {
    let isWhole: Bool

    func body(content: Content) -> some View {
        if isWhole { content.contentShape(Rectangle()) } else { content }
    }
}

/// An inspector slider's row: its name, the slider and its value, whatever the value belongs to; the
/// whole picture's sliders (`LightAdjustmentRow`) and a selected mask's Amount and six are the same row, with
/// its keys, scrubbing, double-click reset and Option clipping view. A right-click on its name, its slider
/// or its value offers that reset by the row's name (`InspectorMenus.sliderRow`), then its page's reset if it is given one; the
/// value keeps its field's own text menu while it is typed in.
/// The slider streams valid values during a drag, then commits one complete edit gesture.
/// Its numeric field rejects invalid input instead of silently clamping a photographer's entry.
///
/// `snapshot` is whatever the value is part of: a typed entry belongs to the snapshot it began on, and
/// is dropped if that has changed by the time it commits (`ManualAdjustmentNumberInput`). It is `Sendable`, a value, so the
/// row's `==`, which SwiftUI calls off the main actor, may compare it. Disable the row with `.disabled`.
struct ManualAdjustmentRow<Snapshot: Equatable & Sendable>: View {
    let spec: AdjustmentSliderSpec
    /// What the control does, which its help tags and VoiceOver's hint begin with.
    let help: String
    @Binding var value: Float
    let snapshot: Snapshot
    /// Which of the value's owner's gestures a drag is in: the owner counts another when it ends one under the row while the pointer
    /// may still be down (a reset, a paste, an undo; `RollModel.lightGestureGeneration`). The row then shows the value it is given,
    /// not the old gesture's steps, and its slider and value drop what they queued and go on from it. A row whose owner never does
    /// leaves it at 0.
    let gesture: Int
    /// One edit gesture, and one undo step: a drag from press to release, or a typed value or reset,
    /// which are set between the two.
    let beginGesture: () -> Void
    let endGesture: () -> Void
    /// The reset of the row's group, under its own in its menu, made as the menu opens.
    let groupReset: (@MainActor () -> MenuEntry)?
    let menuSwitch: (@MainActor () -> MenuEntry)?
    /// How the row is laid out (`ManualAdjustmentRowLayout`).
    let layout: ManualAdjustmentRowLayout
    /// Where inside the spec's range the value may stand just now, when that is less than the range: one end of a range
    /// stops short of the other. The knob, a scrub and a typed value all stop there.
    let limits: ClosedRange<Float>?
    private let onSliderWriteQueued: ((@escaping () -> Void) -> Void)?
    /// `value` as it was when the row was made: what the row shows, and what `==` compares. The body reads this rather than the
    /// binding, so a row is not run again by the model's observation for a write that leaves its value as it was; its parent, which
    /// reads the model, makes it again with the new value.
    private let shown: Float
    /// The newest value of a gesture under way, ahead of `shown` until it ends: a mask's rows write the print alone while they move
    /// (`RollModel.moveMaskValue`), so nothing makes the row again before the release, and the row shows its own steps meanwhile.
    /// Kept with the `gesture` it was made in, so a step of one the owner has since replaced is not shown.
    @State private var live: Live?
    private struct Live: Equatable {
        var value: Float
        var gesture: Int
    }
    @Environment(RollModel.self) private var model
    @FocusState private var numberFocused: Bool
    @FocusState private var resetFocused: Bool
    @State private var number = ""
    @State private var angleSelection: TextSelection?
    @State private var numberEntry: (snapshot: Snapshot, wasEdited: Bool)?
    @State private var validationMessage: String?
    @State private var isDragging = false
    @State private var isHovered = false
    @State private var sliderFocused = false
    /// The value the row last set by its own slider or scrub. A value that is not that one came from elsewhere, a reset, an
    /// undo, a paste or a typed entry: the knob glides to it and the number counts to it, where its own steps are shown at once.
    @State private var written: Float?
    /// When a value last came from elsewhere, which says whether the next is glided to or shown as it comes.
    @State private var arrivals = ValueArrivals()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.valueEntryCommit) private var entryCommit

    init(spec: AdjustmentSliderSpec, help: String, value: Binding<Float>, snapshot: Snapshot, gesture: Int = 0,
         beginGesture: @escaping () -> Void, endGesture: @escaping () -> Void, groupReset: (@MainActor () -> MenuEntry)? = nil, menuSwitch: (@MainActor () -> MenuEntry)? = nil,
         layout: ManualAdjustmentRowLayout = .row, limits: ClosedRange<Float>? = nil,
         onSliderWriteQueued: ((@escaping () -> Void) -> Void)? = nil) {
        self.spec = spec
        self.help = help
        _value = value
        self.snapshot = snapshot
        self.gesture = gesture
        self.beginGesture = beginGesture
        self.endGesture = endGesture
        self.groupReset = groupReset
        self.menuSwitch = menuSwitch
        self.layout = layout
        self.limits = limits
        self.onSliderWriteQueued = onSliderWriteQueued
        shown = value.wrappedValue
    }

    var body: some View {
        // The knob glides and the number counts to a value from elsewhere that comes by itself.
        let glides = !reduceMotion && arrivals.glides(to: current, isOwn: isOwnValue)
        let isExposure = layout == .exposure, isDial = layout == .dial
        let isWholeRow = layout == .row || isExposure || isDial
        let card = RoundedRectangle(cornerRadius: 8)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                if isWholeRow {
                    HStack(spacing: AdjustRowMetric.nameGap) {
                        Text(spec.title)
                            .font(isExposure || isDial ? Graphite.Typeface.label.weight(.semibold) : Graphite.Typeface.label)
                            .foregroundStyle(Graphite.text)
                            .lineLimit(1)
                            .fixedSize()
                            // As in Lightroom, double-clicking the name resets the control, as its knob does.
                            .onTapGesture(count: 2, perform: reset)
                        resetButton
                    }
                    .contentShape(Rectangle())
                    // The slider and the value are AppKit's and give the same table from `menu(for:)`.
                    .contextMenu(entries: menuEntries)
                }
                Spacer(minLength: AdjustRowMetric.spacing)
                if layout == .rangeHigh {
                    Text("to")
                        .font(Graphite.Typeface.small)
                        .foregroundStyle(Graphite.secondaryText)
                        .frame(width: AdjustRowMetric.rangeWord)
                        .accessibilityHidden(true)
                }
                valueField(counts: glides)
                    // The figures, not the field's padding, end where the track does; a range's first stands clear of
                    // "to" and its second.
                    .padding(.trailing, layout == .rangeLow ? AdjustRowMetric.rangeValue + AdjustRowMetric.rangeWord - 4 : -4)
                if isExposure {
                    Text("EV")
                        .font(Graphite.Typeface.caption)
                        .foregroundStyle(Graphite.secondaryText)
                        .padding(.leading, 6)
                        .accessibilityHidden(true)
                }
            }
            .frame(height: isExposure || isDial ? 25 : AdjustRowMetric.line)
            .padding(.horizontal, isDial ? AdjustRowMetric.dialInset : 0)
            AdjustmentSlider(value: Binding(get: { liveValue ?? value }, set: write), spec: spec, gesture: gesture,
                             glides: glides,
                             onEditingChanged: dragChanged, onReset: reset,
                             onFocusChanged: { sliderFocused = $0 }, onClipping: showClipping,
                             isClippingShown: model.lightClipping != nil, menu: menuEntries,
                             showsRuler: isHovered || isDragging, showsEVScale: isExposure, limits: limits,
                             onWriteQueued: onSliderWriteQueued)
                .frame(height: isDial ? AdjustmentSliderControl.dialHeight : isExposure ? 23 : AdjustRowMetric.track)
                .padding(.top, isDial ? 5 : 0)
                .help(isDial ? help + " Drag the dial or swipe along it, Shift for a finer turn. Double-click to reset. Arrows step it, Shift in larger steps."
                      : spec.sliderHelp(help))
            if isExposure {
                HStack {
                    Text("−5")
                    Spacer()
                    Text("0")
                    Spacer()
                    Text("+5")
                }
                .font(.system(size: 9).monospacedDigit())
                .foregroundStyle(Graphite.secondaryText)
                .padding(.horizontal, 5)
                .accessibilityHidden(true)
            }
            if let validationMessage {
                Text(verbatim: validationMessage)
                    .font(Graphite.Typeface.caption)
                    .foregroundStyle(Graphite.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, isDial ? AdjustRowMetric.dialInset : 0)
                    .padding(.bottom, isDial ? 6 : 0)
            }
        }
        .padding(isExposure ? 11 : 0)
        .background {
            if isExposure {
                card.fill(Graphite.ink(0.045))
                    .overlay { card.strokeBorder(Graphite.border, lineWidth: 1) }
            }
        }
        .modifier(RowHitShape(isWhole: isWholeRow))
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isHovered)
        .onAppear { number = spec.formatted(value) }
        // A value from elsewhere: the next of the row's own is its own again.
        .onChange(of: shown) { _, new in
            if written != nil, written != new { written = nil }
        }
        .onChange(of: snapshot) { _, updated in
            if numberFocused, updated != numberEntry?.snapshot { numberFocused = false }
            // The field's own text is written when it takes the keyboard (`numberFocused`), not at each step of a drag: rewriting an
            // AppKit text field 30 times a second cost a mask slider's drag about a twelfth of the main thread (measured, G).
            if !numberFocused { validationMessage = nil }
        }
        .onChange(of: numberFocused) { _, focused in
            if focused {
                numberEntry = (snapshot, false)
                number = spec.formatted(value)
                if spec.isStraighten {
                    // A drag or a new horizon measurement leaves the field's own text stale.
                    // Select the refreshed value for both Tab and a click on the angle.
                    angleSelection = TextSelection(range: number.startIndex..<number.endIndex)
                }
                validationMessage = nil
            } else {
                commitNumber()
                numberEntry = nil
            }
        }
        // Its panel is about to read the values (`ValueEntryCommit`): what is typed here is one of them, or is refused.
        .onChange(of: entryCommit.requests) {
            guard numberFocused else { return }
            commitNumber()
            if validationMessage != nil { entryCommit.rejected?() }
        }
        .onDisappear {
            if numberFocused { commitNumber() }
            if isDragging { isDragging = false; endGesture(); live = nil }
        }
    }

    /// The row's reset: what a double-click on its name or its knob, its reset button, its slider's accessibility action and its
    /// menu do. One gesture, and one undo step, unless it is already there.
    private func reset() {
        numberFocused = false
        setValue(spec.defaultValue)
    }

    /// The row's context menu, made as it opens: its reset, disabled at its default, then its group's; each disabled while the row is
    /// disabled and during its own gesture (a right-click cannot come in a drag's own event loop, but nothing here should depend on that).
    private func menuEntries() -> [MenuEntry] {
        MenuEntry.sections([menuSwitch.map { [$0()] } ?? [], InspectorMenus.sliderRow(title: spec.title, isChanged: current != spec.defaultValue, isEnabled: isEnabled && !isDragging, reset: reset,
                                 group: groupReset?())])
    }

    /// Per-control reset, shown on hover or focus while the control is off its default.
    private var resetButton: some View {
        let isChanged = shown != spec.defaultValue
        return Button(action: reset) {
            Image(systemName: "arrow.counterclockwise")
                .font(.system(size: 9, weight: .medium))
                .frame(width: AdjustRowMetric.resetArrow, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Graphite.secondaryText)
        .focused($resetFocused)
        .disabled(!isChanged)
        .opacity(isChanged && (isHovered || numberFocused || sliderFocused || resetFocused) ? 1 : 0)
        .accessibilityHidden(!isChanged)
        .help("Reset \(spec.title.lowercased()). You can also double-click its name or its slider.")
        .accessibilityLabel("Reset \(spec.title.lowercased())")
    }

    /// The newest value of the gesture under way, if the owner has not replaced it.
    private var liveValue: Float? { live.flatMap { $0.gesture == gesture ? $0.value : nil } }

    /// What the row shows: the gesture's newest value while one moves, else the value it was made with.
    private var current: Float { liveValue ?? shown }

    /// Whether what the row shows is what its own slider or scrub last set.
    private var isOwnValue: Bool { isDragging || written == current }

    /// The value: drawn as text, which follows every step of a drag, until the field takes the keyboard and holds what is typed.
    /// A value come from elsewhere by itself is counted to (`counts`), as the knob glides there.
    private func valueField(counts: Bool) -> some View {
        let isExposure = layout == .exposure
        let isDial = layout == .dial
        let font = isExposure || isDial ? Font.system(size: 20, design: .monospaced) : Graphite.Typeface.number
        return Group {
            if spec.isStraighten {
                TextField(spec.title, text: $number, selection: $angleSelection)
                    .onExitCommand {
                        numberEntry = nil
                        numberFocused = false
                    }
            } else {
                TextField(spec.title, text: $number)
            }
        }
            .modifier(AdjustValueFieldStyle(isFocused: numberFocused, isHovered: isHovered, isZero: current == spec.defaultValue,
                                            showsText: numberFocused,
                                            width: isDial ? 92 : isExposure ? 72 : layout == .row ? AdjustRowMetric.value : AdjustRowMetric.rangeValue,
                                            font: font, height: isExposure || isDial ? 25 : AdjustRowMetric.line))
            .overlay(alignment: .trailing) {
                if !numberFocused {
                    // Counts to a value from elsewhere, as the knob glides there; the row's own steps, and a run from
                    // elsewhere, are shown at once.
                    Animated(value: CGFloat(current)) { counted in
                        // Each figure on the way is put up whole: a fade from one to the next would blur them all.
                        Text(verbatim: spec.formatted(spec.snapped(Float(counted))) + (spec.isStraighten ? "°" : ""))
                            .modifier(AdjustValueTextStyle(isZero: current == spec.defaultValue, font: font))
                            .transaction { $0.animation = nil }
                    }
                    .animation(counts ? Graphite.Motion.value : nil, value: current)
                    .accessibilityHidden(true)
                }
            }
            .overlay {
                if !numberFocused {
                    ValueScrubber(spec: spec, value: current, gesture: gesture, onEditingChanged: dragChanged,
                                  onScrub: write, onClick: { numberFocused = true }, onClipping: showClipping, menu: menuEntries)
                        .help(spec.entryHelp(help) + " Drag left or right over the value to change it, Shift in larger steps.")
                }
            }
            .focused($numberFocused)
            .background {
                if numberFocused {
                    NumberEntryEditObserver {
                        if numberFocused { numberEntry?.wasEdited = true }
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .onSubmit { commitNumber(); numberFocused = false }
            .accessibilityLabel("\(spec.title) value")
            .accessibilityValue(spec.spoken(current))
            .accessibilityHint(validationMessage ?? spec.entryHelp(help))
            .help(spec.entryHelp(help))
    }

    /// A drag of the slider or over the value: one edit gesture, and one undo step, from press to release.
    private func dragChanged(_ editing: Bool) {
        if editing {
            if numberFocused { commitNumber(); numberFocused = false }
            isDragging = true
            beginGesture()
        } else {
            isDragging = false
            endGesture()
            live = nil
        }
    }

    /// `asked` inside `limits`, where the row has them.
    private func limited(_ asked: Float) -> Float {
        limits.map { min($0.upperBound, max($0.lowerBound, asked)) } ?? asked
    }

    /// A step of the slider or the scrub: shown at once by the row, and written through the binding. Held to the row's
    /// limits here, since a scrub counts along the spec's whole range: unheld, a range's end scrubbed past the other showed a
    /// number the value never took, and its knob stood beyond the other's until the gesture ended.
    private func write(_ asked: Float) {
        let newValue = limited(asked)
        let step = Live(value: newValue, gesture: gesture)
        if isDragging, live != step { live = step }
        if written != newValue { written = newValue }
        value = newValue
    }

    private func showClipping(_ on: Bool) {
        model.lightClipping = on ? spec.clipping : nil
    }

    private func commitNumber() {
        switch ManualAdjustmentNumberInput.resolve(number, spec: spec, entry: numberEntry, current: snapshot) {
        case .value(let stepped):
            setValue(stepped)
        case .invalid:
            validationMessage = spec.entryLimits
        case nil, .superseded:
            number = spec.formatted(value)
            validationMessage = nil
        }
    }

    private func setValue(_ asked: Float) {
        numberEntry?.wasEdited = false
        let newValue = limited(asked)
        if newValue != value {
            beginGesture()
            value = newValue
            endGesture()
        }
        number = spec.formatted(newValue)
        validationMessage = nil
    }
}

extension ManualAdjustments.Control {
    var adjustmentHelp: String {
        switch self {
        case .exposure: "Change scene exposure entering the film, in EV. +1 EV doubles the light; Rated at remains independent."
        case .contrast: "Separate or soften dark and light print tones around the midtones."
        case .highlights: "Brighten or compress upper tonal detail before the film is developed."
        case .shadows: "Lift or deepen lower tonal detail before the film is developed."
        case .whites: "Raise or lower the brightest print tones."
        case .blacks: "Lift the darkest print tones for a softer black, or deepen them."
        }
    }
}

extension PrintBalance.Control {
    var adjustmentHelp: String {
        switch self {
        case .warmth: "Print the frame warmer or cooler through the stock’s paper."
        case .magenta: "Print the frame toward magenta or green through the stock’s paper."
        }
    }
}

extension Presence.Control {
    var adjustmentHelp: String {
        switch self {
        case .texture: "Bring out or smooth fine detail before the film is developed."
        case .clarity: "Strengthen or soften local contrast before the film is developed."
        case .dehaze: "Clear or add atmospheric haze in the scene's light, before Exposure."
        case .vibrance: "Intensify muted print colours more than vivid ones, sparing skin tones, or mute them."
        case .saturation: "Intensify or mute every print colour alike; at −100 the print is grey."
        }
    }
}

extension ManualAdjustments.Slider {
    var adjustmentHelp: String {
        switch self {
        case .light(let control): control.adjustmentHelp
        case .balance(let control): control.adjustmentHelp
        case .presence(let control): control.adjustmentHelp
        case .lens(let control):
            switch control {
            case .distortion: "Adjust the amount of distortion correction."
            case .vignette: "Brighten or darken the corners before the film is developed."
            case .vignetteMidpoint: "Set how far the vignetting reaches toward the centre."
            case .purpleAmount: "Remove purple fringes along edges; higher amounts reach farther from clean colour."
            case .purpleHueLow: "Set the low end of the purple fringe hues; it stops 10 below the high end."
            case .purpleHueHigh: "Set the high end of the purple fringe hues; it stops 10 above the low end."
            case .greenAmount: "Remove green fringes along edges; higher amounts reach farther from clean colour."
            case .greenHueLow: "Set the low end of the green fringe hues; it stops 10 below the high end."
            case .greenHueHigh: "Set the high end of the green fringe hues; it stops 10 above the low end."
            }
        case .geometry(let control):
            switch control {
            case .straighten: "Rotate the picture to level its horizon, clockwise for positive values."
            case .vertical: "Correct verticals that converge, as if the camera were tilted up or down."
            case .horizontal: "Correct horizontals that converge, as if the camera were turned left or right."
            case .aspect: "Stretch the picture wider or taller after the perspective correction."
            case .scale: "Enlarge or shrink the corrected picture."
            case .offsetX: "Move the corrected picture left or right."
            case .offsetY: "Move the corrected picture up or down."
            }
        }
    }
}

/// A row compared by what it shows: its control, its value, its snapshot and its gesture (the gestures' closures do the same thing for
/// the same control). With `.equatable()` a write elsewhere that leaves these as they were runs no body (G: six rows were about 0.35 s of
/// every 8).
extension ManualAdjustmentRow: Equatable {
    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.spec == b.spec && a.shown == b.shown && a.snapshot == b.snapshot && a.gesture == b.gesture && a.help == b.help
            && a.layout == b.layout && a.limits == b.limits
    }
}

import AppKit
import ArgentCore
import ArgentRoll
import SwiftUI

struct ManualAdjustmentsView: View {
    let frame: Frame
    @Environment(RollModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lens: (file: LensFile, hasProfile: Bool)?
    @State private var isCompact = false
    @State private var isScrolled = false

    var body: some View {
        let panel = RoundedRectangle(cornerRadius: Graphite.Metric.workspaceRadius, style: .continuous)
        let navigation = model.inspectorNavigation, page = navigation.page
        HStack(spacing: 0) {
            AdjustSpine(frame: frame)
            VStack(spacing: 0) {
                head(page)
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
        .focusEffectDisabled()
        .foregroundStyle(Graphite.text)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Adjustments for this frame")
        .task(id: Preparation(source: FrameSourceRequest(frame: frame.url, source: model.sourceStamp(for: frame)),
                              opening: model.manualGeneration)) {
            await model.prepareManualAdjustments(for: frame)
        }
        .task(id: FrameSourceRequest(frame: frame.url, source: model.sourceStamp(for: frame))) {
            lens = nil
            guard let file = await model.films?.lensFile(for: frame), !Task.isCancelled else { return }
            let hasProfile = if case .file = LensResolver.availability(file).distortion { true } else { false }
            lens = (file, hasProfile)
        }
        .onChange(of: page) { _, _ in isScrolled = false }
        #if DEBUG
        .onChange(of: frame.url, initial: true) { ReadyProbe.note(.panel, on: frame.url) }
        #endif
        .onDisappear { model.isComparingAuto = false; model.lightClipping = nil; model.histogramZone = nil }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { model.isComparingAuto = false; model.lightClipping = nil }
        }
    }

    /// The same roll opened again has the same frames, and this view can still be leaving when one is shown.
    private struct Preparation: Hashable {
        var source: FrameSourceRequest
        var opening: UUID
    }

    static func showsHistogram(_ page: AdjustInspectorPage) -> Bool {
        if case .focus(let tab) = page { tab.showsHistogram } else { false }
    }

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
    @Entry var isCompactAdjustInspector = false
}

private struct PageEntry: ViewModifier {
    let shift: CGFloat
    let opacity: Double

    func body(content: Content) -> some View {
        content.offset(y: shift).opacity(opacity)
    }
}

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
    func revealsEdit(_ destination: InspectorDestination) -> some View {
        modifier(RevealedEdit(destination: destination))
    }
}

private struct AdjustSaveLine: View {
    let frame: Frame
    @Environment(RollModel.self) private var model

    var body: some View {
        let status = model.adjustSaveStatus(for: frame)
        if case .failed(let message) = status {
            StatusLabel(symbol: "exclamationmark.triangle", text: "Not saved", isCompact: true)
                .help(message)
        } else {
            let isSaving = status == .saving, isSaved = status == .saved
            StatusLabel(symbol: isSaved || isSaving ? "checkmark" : "circle",
                        text: isSaving ? "Saving…" : isSaved ? "Saved" : "No adjustments", isBusy: isSaving, isCompact: true)
                .help(isSaving ? "Saving adjustments"
                      : isSaved ? "This frame's adjustments are saved. They save automatically as you make them."
                      : "This frame shows \(model.startingPoint(for: frame) == .original ? "the Original" : "Auto") as it is. Adjustments save automatically as you make them.")
        }
    }
}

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

extension AdjustInspectorTab {
    var sliderRuns: [[ManualAdjustments.Slider]] {
        switch self {
        case .light: [[.light(.exposure)], [.light(.contrast)], [.light(.highlights), .light(.shadows)], [.light(.whites), .light(.blacks)]]
        case .color: [PrintBalance.Control.allCases.map(ManualAdjustments.Slider.balance), Self.colorPresence.map(ManualAdjustments.Slider.presence)]
        case .detail: [Self.detailPresence.map(ManualAdjustments.Slider.presence)]
        case .curve, .masks, .remove, .crop, .lens: []
        }
    }

    func sliderRuns(monochrome: Bool, keepsBalance: Bool) -> [[ManualAdjustments.Slider]] {
        sliderRuns.filter { run in !monochrome || keepsBalance || !run.contains(where: Self.isBalance) }
    }

    static func isBalance(_ slider: ManualAdjustments.Slider) -> Bool {
        if case .balance = slider { true } else { false }
    }
}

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
                .padding(.top, index == 0 ? 0 : runs[index - 1] == [.light(.exposure)] ? AdjustRowMetric.cardSpacing : AdjustRowMetric.pairSpacing)
            }
        }
        .disabled(!model.canAdjust(frame))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(tab.title) adjustments for this frame")
    }
}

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

private struct AdjustStartingPoint: View {
    let frame: Frame
    @Environment(RollModel.self) private var model
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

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

    static func resolve<Snapshot: Equatable>(_ text: String, spec: AdjustmentSliderSpec,
                                             startingAt: Snapshot?, current: Snapshot,
                                             locale: Locale = .current) -> Result {
        guard let startingAt, startingAt == current else { return .superseded }
        guard let parsed = parse(text, locale: locale), spec.range.contains(parsed) else { return .invalid }
        return .value(spec.snapped(parsed))
    }

    static func resolve<Snapshot: Equatable>(_ text: String, spec: AdjustmentSliderSpec,
                                             entry: (snapshot: Snapshot, wasEdited: Bool)?, current: Snapshot,
                                             locale: Locale = .current) -> Result? {
        if let entry, !entry.wasEdited, entry.snapshot == current { return nil }
        return resolve(text, spec: spec, startingAt: entry?.snapshot, current: current, locale: locale)
    }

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

enum AdjustRowMetric {
    static let line: CGFloat = 18
    static let track: CGFloat = 16
    static let nameGap: CGFloat = 1
    static let resetArrow: CGFloat = 12
    static let value: CGFloat = 46
    static let spacing: CGFloat = 6
    static let rangeValue: CGFloat = 34
    static let rangeWord: CGFloat = 16
    static let rowSpacing: CGFloat = 6
    static let pairSpacing: CGFloat = 14
    static let sectionSpacing: CGFloat = 16
    static let cardSpacing: CGFloat = 20
    static let dialInset: CGFloat = 12
}

struct AdjustValueFieldStyle: ViewModifier {
    var isFocused: Bool
    var isHovered: Bool
    var isZero: Bool

    var showsText = true
    var width = AdjustRowMetric.value
    var font = Graphite.Typeface.number
    var height = AdjustRowMetric.line

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        content
            .textFieldStyle(.plain)
            .focusEffectDisabled()
            .font(font)
            .multilineTextAlignment(.trailing)
            .foregroundStyle(!showsText ? AnyShapeStyle(Color.clear) : AnyShapeStyle(isZero && !isFocused ? Graphite.tertiaryText : Graphite.text))
            .padding(.horizontal, 4)
            .frame(height: height)
            .background(shape.fill(isFocused ? Graphite.control : isHovered ? Graphite.hoverFill : .clear))
            .frame(width: width)
    }
}

struct AdjustValueTextStyle: ViewModifier {
    var isZero: Bool
    var font = Graphite.Typeface.number

    func body(content: Content) -> some View {
        content
            .font(font)
            .foregroundStyle(isZero ? Graphite.tertiaryText : Graphite.text)
            .lineLimit(1)
            .padding(.horizontal, 4)
    }
}

@MainActor
final class ValueArrivals {
    private var last: (value: Float, glides: Bool)?
    private var lastFromElsewhere: CFTimeInterval?
    private let now: () -> CFTimeInterval

    init(now: @escaping () -> CFTimeInterval = CACurrentMediaTime) {
        self.now = now
    }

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

struct LightAdjustmentRow: View {
    let frame: Frame
    let slider: ManualAdjustments.Slider
    @Environment(RollModel.self) private var model

    var body: some View {
        let gesture = model.lightGestureGeneration
        ManualAdjustmentRow(spec: .light(slider), help: slider.adjustmentHelp,
                            value: Binding(get: { model.manualAdjustments(for: frame).value(for: slider) },
                                           set: { if model.lightGestureGeneration == gesture { model.moveLight(slider, to: $0, for: frame) } }),
                            snapshot: model.manualAdjustments(for: frame),
                            gesture: gesture,
                            beginGesture: { model.beginLightAdjusting(for: frame) },
                            endGesture: { model.endLightAdjusting(for: frame) },
                            groupReset: groupReset,
                            layout: slider == .light(.exposure) ? .exposure : .row,
                            onSliderWriteQueued: { model.queuedLightSliderWrite = (frame.url, gesture, $0) })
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

struct ValueEntryCommit: Sendable {
    var requests = 0
    var rejected: (@MainActor @Sendable () -> Void)?
}

extension EnvironmentValues {
    @Entry var valueEntryCommit = ValueEntryCommit()
}

enum ManualAdjustmentRowLayout: Equatable, Sendable {
    case row, exposure
    case dial
    case rangeLow, rangeHigh
}

private struct RowHitShape: ViewModifier {
    let isWhole: Bool

    func body(content: Content) -> some View {
        if isWhole { content.contentShape(Rectangle()) } else { content }
    }
}

struct ManualAdjustmentRow<Snapshot: Equatable & Sendable>: View {
    let spec: AdjustmentSliderSpec
    let help: String
    @Binding var value: Float
    let snapshot: Snapshot
    let gesture: Int
    let beginGesture: () -> Void
    let endGesture: () -> Void
    let groupReset: (@MainActor () -> MenuEntry)?
    let menuSwitch: (@MainActor () -> MenuEntry)?
    let layout: ManualAdjustmentRowLayout
    let limits: ClosedRange<Float>?
    private let onSliderWriteQueued: ((@escaping () -> Void) -> Void)?
    private let shown: Float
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
    @State private var written: Float?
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
                            .onTapGesture(count: 2, perform: reset)
                        resetButton
                    }
                    .contentShape(Rectangle())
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
        .onChange(of: shown) { _, new in
            if written != nil, written != new { written = nil }
        }
        .onChange(of: snapshot) { _, updated in
            if numberFocused, updated != numberEntry?.snapshot { numberFocused = false }
            if !numberFocused { validationMessage = nil }
        }
        .onChange(of: numberFocused) { _, focused in
            if focused {
                numberEntry = (snapshot, false)
                number = spec.formatted(value)
                if spec.isStraighten {
                    angleSelection = TextSelection(range: number.startIndex..<number.endIndex)
                }
                validationMessage = nil
            } else {
                commitNumber()
                numberEntry = nil
            }
        }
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

    private var liveValue: Float? { live.flatMap { $0.gesture == gesture ? $0.value : nil } }

    private var current: Float { liveValue ?? shown }

    private var isOwnValue: Bool { isDragging || written == current }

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
                    Animated(value: CGFloat(current)) { counted in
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

    private func limited(_ asked: Float) -> Float {
        limits.map { min($0.upperBound, max($0.lowerBound, asked)) } ?? asked
    }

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

extension ManualAdjustmentRow: Equatable {
    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.spec == b.spec && a.shown == b.shown && a.snapshot == b.snapshot && a.gesture == b.gesture && a.help == b.help
            && a.layout == b.layout && a.limits == b.limits
    }
}

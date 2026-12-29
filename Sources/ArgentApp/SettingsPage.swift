import ArgentRoll
import SwiftUI

extension EnvironmentValues {
    @Entry var settingsIsCompact = false
    @Entry var settingsPaneRise: CGFloat = 0
}

/// Fades a pane in while its words rise into place. The scroll view holding them stays still: one moved as it comes in
/// takes its distance from the title strip on the way, and rests that much too high.
struct SettingsPaneArrival: Transition {
    let rise: CGFloat

    func body(content: Content, phase: TransitionPhase) -> some View {
        content
            .environment(\.settingsPaneRise, phase == .willAppear ? rise : 0)
            .opacity(phase == .willAppear ? 0 : 1)
    }

    struct Words: ViewModifier {
        @Environment(\.settingsPaneRise) private var rise

        func body(content: Content) -> some View { content.offset(y: rise) }
    }
}

struct SettingsPage: View {
    private static let columnWidth: CGFloat = 640
    private static let compactBelow: CGFloat = 660
    private static let paneTop = "settingsPaneTop"

    @Environment(RollModel.self) private var model
    @Environment(AgentState.self) private var agents: AgentState?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var isConfirmingModelRemoval = false
    @State private var isConfirmingRemoveModelRemoval = false
    @State private var paneWidth = CGFloat.infinity

    var body: some View {
        let pane = model.settingsPane
        HStack(spacing: 0) {
            SettingsIndex(selection: pane, summary: summary(of:)) { model.settingsPane = $0 }
            ZStack {
                paneScroll(pane)
                    .id(pane)
                    .transition(AsymmetricTransition(insertion: SettingsPaneArrival(rise: reduceMotion ? 0 : 6), removal: .identity))
            }
            .animation(reduceMotion ? nil : Graphite.Motion.panel, value: pane)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { paneWidth = $0 }
            .overlay(alignment: .bottom) {
                AgentKnockFootNotice()
                    .padding(.bottom, Graphite.Metric.edge)
            }
        }
        .overlay(alignment: .topTrailing) {
            CloseButton(help: "Close settings", bordered: true) { model.closeSettingsPage() }
                .keyboardShortcut(.cancelAction)
                .disabled(model.isSheetShown)
                .padding(Graphite.Metric.edge)
        }
        .alert("Remove Mask Models?", isPresented: $isConfirmingModelRemoval) {
            Button("Remove", role: .destructive) {
                Task { await model.removeDownloadedMaskModels() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if model.maskModelsInstallState == .downloaded {
                Text("Removes the downloaded mask models (\(model.maskModels.installedSizeWords)) and their compiled caches. Sky, Subject and Background will require downloading the models again.")
            } else {
                Text("Removes the downloaded mask models and their compiled caches. Sky, Subject and Background will require downloading the models again.")
            }
        }
        .alert("Delete Remove’s Model?", isPresented: $isConfirmingRemoveModelRemoval) {
            Button("Delete", role: .destructive) {
                Task { await model.removeDownloadedRemoveModel() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if model.removeModelInstallState == .downloaded {
                Text("Deletes the downloaded model (\(model.removeModel.installedSizeWords)) and the copies compiled of it for this Mac. Removals already made stay. Remove will offer the download again.")
            } else {
                Text("Deletes what is on disk of the downloaded model and the copies compiled of it for this Mac. Removals already made stay. Remove will offer the download again.")
            }
        }
        .onAppear {
            model.maskModels.markStatusSeen()
            model.removeModel.markStatusSeen()
        }
        .onChange(of: model.maskModels.noticeKind) { _, _ in model.maskModels.markStatusSeen() }
        .onChange(of: model.removeModel.noticeKind) { _, _ in model.removeModel.markStatusSeen() }
        .focusEffectDisabled()
    }

    private func paneScroll(_ pane: SettingsPane) -> some View {
        let isCompact = paneWidth < Self.compactBelow
        return ScrollViewReader { proxy in
            ScrollView {
                paneBody(pane)
                    .environment(\.settingsIsCompact, isCompact)
                    .frame(maxWidth: Self.columnWidth, alignment: .leading)
                    .padding(.horizontal, isCompact ? 28 : 36)
                    .padding(.top, 20)
                    .padding(.bottom, 40)
                    .frame(maxWidth: .infinity)
                    .modifier(SettingsPaneArrival.Words())
                    .id(Self.paneTop)
            }
            .scrollBounceBehavior(.basedOnSize)
            .onAppear { scrollToPendingSection(proxy: proxy) }
            .onChange(of: model.pendingSettingsSection) { scrollToPendingSection(proxy: proxy) }
            .onChange(of: model.settingsTopRequests) { scroll(proxy, to: Self.paneTop) }
        }
    }

    @ViewBuilder private func paneBody(_ pane: SettingsPane) -> some View {
        let settings = AppearanceSettings.shared
        VStack(alignment: .leading, spacing: 0) {
            switch pane {
            case .appearance:
                SettingsPaneHeading(pane: pane)
                SettingsAppearance(settings: settings)
                    .padding(.top, 20)
            case .workspace:
                SettingsPaneHeading(pane: pane)
                sectionHeading("Window shell", isFirst: true, reset: InspectorReset(
                    title: "Reset window shell", help: "Restore the default window shell settings",
                    isEnabled: !settings.shellIsAtDefaults, action: settings.resetShell))
                WindowShellCard(settings: settings)
                sectionHeading("Frame view", reset: InspectorReset(
                    title: "Reset frame view", help: "Restore the default surround, intensity and edge shadow",
                    isEnabled: !settings.frameSurroundIsAtDefaults, action: settings.resetFrameSurround))
                FrameSurroundCard(settings: settings)
                sectionHeading("Rolls")
                RollsSettingsCard(settings: settings)
            case .models:
                SettingsPaneHeading(pane: pane)
                sectionHeading("Mask models", isFirst: true)
                    .id(SettingsSection.maskModels)
                MaskModelsSettingsCard(isConfirmingRemoval: $isConfirmingModelRemoval)
                sectionHeading(ModelPackWords.removeModel.title)
                    .id(SettingsSection.removeModel)
                RemoveModelSettingsCard(isConfirmingRemoval: $isConfirmingRemoveModelRemoval)
            case .develop:
                SettingsPaneHeading(pane: pane)
                DevelopMemoryCard(settings: model.developMemory)
                    .padding(.top, 20)
                SettingsFootnote(text: "Format, color space and destination are kept with each roll, on its Develop page (⌘D)")
                    .padding(.top, Graphite.Metric.m)
            case .agents:
                SettingsPaneHeading(pane: pane)
                AgentsSettingsSection()
                    .padding(.top, 20)
            case .updates:
                SettingsPaneHeading(pane: pane)
                UpdatesCard(updates: model.updates)
                    .padding(.top, 20)
            case .about:
                SettingsAbout()
            }
        }
    }

    private func scrollToPendingSection(proxy: ScrollViewProxy) {
        guard let target = model.pendingSettingsSection, target.pane == model.settingsPane else { return }
        model.pendingSettingsSection = nil
        if target.isWholePane { scroll(proxy, to: Self.paneTop) } else { scroll(proxy, to: target) }
    }

    private func scroll(_ proxy: ScrollViewProxy, to target: some Hashable) {
        if reduceMotion {
            proxy.scrollTo(target, anchor: .top)
        } else {
            withAnimation(Graphite.Motion.surface) { proxy.scrollTo(target, anchor: .top) }
        }
    }

    private func sectionHeading(_ title: String, isFirst: Bool = false, reset: InspectorReset? = nil) -> some View {
        PageSectionHeading(title: title, reset: reset)
            .frame(height: 20)
            .padding(.top, isFirst ? 22 : 28)
            .padding(.bottom, Graphite.Metric.m)
    }

    private func summary(of pane: SettingsPane) -> String {
        switch pane {
        case .appearance:
            SettingsSummary.appearance(.shared)
        case .workspace:
            SettingsSummary.workspace(showsAmbientSurround: AppearanceSettings.shared.showsAmbientSurround && contrast != .increased)
        case .models:
            SettingsSummary.models([(model.maskModels.phase, model.maskModelsInstallState.isInstalled),
                                    (model.removeModel.phase, model.removeModelInstallState.isInstalled)])
        case .develop:
            SettingsSummary.develop(model.developMemory)
        case .agents:
            SettingsSummary.agents(isEnabled: agents?.isEnabled == true,
                                   connected: agents?.orderedConnections.count { if case .ended = $0.grant { false } else { true } } ?? 0)
        case .updates:
            SettingsSummary.updates(model.updates.channel)
        case .about:
            About.shortVersionText()
        }
    }
}

struct SettingsPaneHeading: View {
    let pane: SettingsPane

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: pane.title)
                .font(Graphite.Typeface.panelTitle)
                .foregroundStyle(Graphite.text)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: pane.note)
                .font(Graphite.Typeface.body)
                .foregroundStyle(Graphite.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.trailing, 40)
    }
}

struct SettingsFootnote: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "info.circle")
            .font(Graphite.Typeface.small)
            .foregroundStyle(Graphite.tertiaryText)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct SettingsRow<Control: View>: View {
    let title: String
    let note: String
    var labelWidth: CGFloat?
    var pill: String?
    @ViewBuilder let control: () -> Control

    var body: some View {
        HStack(spacing: Graphite.Metric.inspectorPadding) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: Graphite.Metric.s) {
                    Text(verbatim: title)
                        .font(Graphite.Typeface.row)
                        .foregroundStyle(Graphite.text)
                        .accessibilityHidden(true)
                    if let pill { Pill(text: pill) }
                }
                Text(verbatim: note)
                    .font(Graphite.Typeface.small)
                    .foregroundStyle(Graphite.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(width: labelWidth, alignment: .leading)
            .frame(maxWidth: labelWidth ?? .infinity, alignment: .leading)
            control()
        }
        .padding(.horizontal, Graphite.Metric.inspectorPadding)
        // What a two-line row's least height leaves it, so a longer note stands in from the dividers as far.
        .padding(.vertical, 13)
        .frame(minHeight: 62)
    }
}

struct SettingsPercentField: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let percent = value.formatted(.percent.precision(.fractionLength(0)))
        let wholePercent = Binding(get: { value }, set: { value = ($0 * 100).rounded() / 100 })
        SliderField(valueWidth: 54) {
            Text(percent)
                .font(Graphite.Typeface.number)
                .foregroundStyle(Graphite.text)
                .accessibilityHidden(true)
        } slider: {
            Slider(value: wholePercent, in: range)
                .controlSize(.small)
                .tint(Graphite.selection)
                .accessibilityLabel(title)
                .accessibilityValue(percent)
        }
        .opacity(isEnabled ? 1 : 0.42)
    }
}

private struct WindowShellCard: View {
    @Bindable var settings: AppearanceSettings
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.settingsIsCompact) private var isCompact

    var body: some View {
        let shell = settings.shellStyle(reduceTransparency: reduceTransparency)
        let allowsGrain = contrast != .increased
        let labelWidth: CGFloat = isCompact ? 236 : 262
        VStack(spacing: 0) {
            SettingsRow(title: "Transparency",
                        note: reduceTransparency ? "Reduce Transparency is on, so the shell is opaque"
                            : "How much desktop frost shows through",
                        labelWidth: labelWidth) {
                SettingsPercentField(title: "Transparency", value: $settings.shellTransparency,
                                     range: AppearanceSettings.transparencyRange)
                    .disabled(reduceTransparency)
            }
            SectionDivider()
            SettingsRow(title: "Tint saturation", note: saturationNote(shell.saturationControl), labelWidth: labelWidth) {
                SettingsPercentField(title: "Tint saturation", value: $settings.shellTintSaturation,
                                     range: AppearanceSettings.tintSaturationRange)
                    .disabled(shell.saturationControl != .available)
            }
            SectionDivider()
            SettingsRow(title: "Grain",
                        note: allowsGrain ? "How much fine grain shows on the shell" : "Increase Contrast hides the grain",
                        labelWidth: labelWidth) {
                SettingsPercentField(title: "Shell grain", value: $settings.shellGrain, range: AppearanceSettings.shellGrainRange)
                    .disabled(!allowsGrain)
            }
            SectionDivider()
            SettingsRow(title: "Keep transparency when inactive", note: "Keep the desktop frost visible when another window has focus") {
                InspectorSwitch(title: "Keep transparency when inactive", isOn: settings.keepsTransparencyWhenInactive,
                                help: "Turn off to use the standard macOS inactive window appearance") {
                    settings.keepsTransparencyWhenInactive.toggle()
                }
                .disabled(reduceTransparency)
            }
        }
        .graphitePageCard()
    }

    private func saturationNote(_ control: WindowShellStyle.SaturationControl) -> String {
        switch control {
        case .available: "At 100%, the tint matches the theme"
        case .neutral: "\(settings.theme.name)’s tint has no color to adjust"
        case .transparent: "Lower transparency to show the tint"
        }
    }
}

private struct FrameSurroundCard: View {
    @Bindable var settings: AppearanceSettings
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.settingsIsCompact) private var isCompact

    var body: some View {
        let specimenFraction = isCompact ? 0.25 : 0.30
        let controlWidth: CGFloat = isCompact ? 164 : 196
        let allowsAmbient = contrast != .increased
        let ambientActive = settings.showsAmbientSurround && allowsAmbient
        let surroundHelp = "Ambient diffuses colors from the open photograph into the surround; Neutral keeps a flat gray surround"
        let showsSurround = Binding(get: { settings.showsAmbientSurround }, set: { settings.setShowsAmbientSurround($0) })
        VStack(alignment: .leading, spacing: Graphite.Metric.m) {
            SplitCardLayout(leadingFraction: specimenFraction) {
                FrameSurroundSpecimen(palette: settings.palette, ambient: ambientActive,
                                      intensity: settings.ambientSurroundIntensity,
                                      blends: settings.blendsAmbientSurround,
                                      showsShadow: ambientActive && settings.showsAmbientSurroundShadow)
                    .overlay(alignment: .trailing) { Graphite.hairline.frame(width: 1) }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)

                VStack(spacing: 0) {
                    SettingsRow(title: "Surround", note: surroundNote) {
                        GraphiteSegmented(
                            selection: showsSurround,
                            segments: [
                                .init(value: true, title: "Ambient", help: surroundHelp),
                                .init(value: false, title: "Neutral", help: surroundHelp),
                            ],
                            size: .large,
                            fillsWidth: true
                        )
                        .frame(width: controlWidth)
                        .disabled(!allowsAmbient)
                        .accessibilityLabel("Frame surround")
                    }
                    SectionDivider()
                    SettingsRow(title: "Smooth blend", note: "The frame melts into its surround") {
                        InspectorSwitch(title: "Smooth surround blend", isOn: settings.blendsAmbientSurround,
                                        help: "Carries the photograph softly past its edges while Ambient is on; off keeps a crisp edge with a glow behind it") {
                            settings.setBlendsAmbientSurround(!settings.blendsAmbientSurround)
                        }
                        .disabled(!ambientActive)
                    }
                    SectionDivider()
                    SettingsRow(title: "Intensity", note: "How strongly the frame tints it") {
                        SettingsPercentField(title: "Intensity", value: $settings.ambientSurroundIntensity,
                                             range: AppearanceSettings.ambientSurroundIntensityRange)
                            .frame(width: controlWidth)
                            .disabled(!ambientActive)
                    }
                    SectionDivider()
                    SettingsRow(title: "Edge shadow", note: "A soft shadow under the frame") {
                        InspectorSwitch(title: "Ambient edge shadow", isOn: settings.showsAmbientSurroundShadow,
                                        help: "Adds a soft grounding shadow just outside the photograph while Ambient is on") {
                            settings.setShowsAmbientSurroundShadow(!settings.showsAmbientSurroundShadow)
                        }
                        .disabled(!ambientActive)
                    }
                }
            }
            .graphitePageCard()

            SettingsFootnote(text: "View › Gray Surround (⇧⌘G) \(ambientActive ? "always " : "")switches to 18% gray for proofing")
        }
    }

    private var surroundNote: String {
        if contrast == .increased { return "Increase Contrast keeps the surround neutral" }
        return settings.showsAmbientSurround ? "Colors from the open frame" : "Flat gray in every theme"
    }
}

struct SplitCardLayout: Layout {
    let leadingFraction: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else { return .zero }
        let trailingFraction = max(0.01, 1 - leadingFraction)
        let width: CGFloat
        if let proposed = proposal.width {
            width = max(0, proposed)
        } else {
            width = subviews[1].sizeThatFits(.unspecified).width / trailingFraction
        }
        let trailing = subviews[1].sizeThatFits(ProposedViewSize(width: width * trailingFraction, height: proposal.height))
        return CGSize(width: width, height: trailing.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let leadingWidth = bounds.width * leadingFraction
        subviews[0].place(at: bounds.origin,
                          proposal: ProposedViewSize(width: leadingWidth, height: bounds.height))
        subviews[1].place(at: CGPoint(x: bounds.minX + leadingWidth, y: bounds.minY),
                          proposal: ProposedViewSize(width: bounds.width - leadingWidth, height: bounds.height))
    }
}

private struct RollsSettingsCard: View {
    let settings: AppearanceSettings
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isVisible = false

    var body: some View {
        let allowsBackdrop = contrast != .increased
        VStack(spacing: 0) {
            SettingsRow(title: "Backdrop",
                        note: allowsBackdrop ? "Grain drifts behind the Rolls page and follows the pointer"
                            : "Increase Contrast hides the backdrop") {
                InspectorSwitch(title: "Rolls backdrop", isOn: settings.showsOpenRollBackdrop,
                                help: "On shows grain drifting behind the Rolls page; Off leaves the page plain") {
                    settings.setShowsOpenRollBackdrop(!settings.showsOpenRollBackdrop)
                }
                .disabled(!allowsBackdrop)
            }
            .background {
                if isVisible && settings.showsOpenRollBackdrop && allowsBackdrop {
                    OpenRollBackdrop(column: .zero, heroZone: nil, hero: .ready, reduceMotion: reduceMotion)
                        .mask {
                            LinearGradient(stops: [.init(color: .clear, location: 0.36), .init(color: .white, location: 0.78)],
                                           startPoint: .leading, endPoint: .trailing)
                        }
                        .opacity(0.75)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .clipped()
            SectionDivider()
            SettingsRow(title: "Film edges",
                        note: "Show sprocket holes and frame numbers in Filmstrips view") {
                InspectorSwitch(title: "Show film edges", isOn: settings.showsFilmEdges,
                                help: "Show filmstrip perforations and frame numbers when browsing Rolls as filmstrips") {
                    settings.showsFilmEdges.toggle()
                }
            }
            SectionDivider()
            SettingsRow(title: "Import sources",
                        note: "Show the source card or volume beside each roll in Filmstrips view") {
                InspectorSwitch(title: "Show import sources", isOn: settings.showsRollSources,
                                help: "Show where each roll was imported from when browsing Rolls as filmstrips") {
                    settings.showsRollSources.toggle()
                }
            }
        }
        .graphitePageCard()
        .onScrollVisibilityChange(threshold: 0.01) { isVisible = $0 }
    }
}

struct MaskModelsSettingsCard: View {
    @Binding var isConfirmingRemoval: Bool
    @Environment(RollModel.self) private var model

    private static let modelsSummary = "S3OD-sod, EoMT, ViTMatte-S and Depth Anything 3 Mono-Large · Person uses macOS Vision"

    var body: some View {
        let download = model.maskModels
        let installState = model.maskModelsInstallState
        VStack(spacing: 0) {
            switch download.phase {
            case .running(let step):
                ModelPackRunningRow(title: Self.stepTitle(step, sizeWords: download.sizeWords), step: step,
                                    note: "Downloading in the background. You can keep working while they install.") { download.cancel() }
                SectionDivider()
                licencesRow(note: "Non\u{2011}commercial use for Sky, Subject and Background; Depth Anything 3 is under Apache 2.0")
            case .failed(let why):
                SettingsRow(title: "Download failed", note: why) {
                    HStack(spacing: Graphite.Metric.s) {
                        Button("Dismiss") { download.clearOutcome() }
                            .buttonStyle(.graphite(.quiet))
                            .fixedSize()
                        Button("Try Again") { download.start() }
                            .buttonStyle(.graphite(.secondary))
                            .fixedSize()
                    }
                }
                SectionDivider()
                licencesRow(note: Self.modelsSummary)
            case .idle, .done:
                installedOrMissingBody(download: download, state: installState)
            }
        }
        .graphitePageCard()
    }

    @ViewBuilder private func installedOrMissingBody(download: MaskModelsDownload, state: MaskModelsInstallState) -> some View {
        switch state {
        case .downloaded:
            SettingsRow(title: "Installed",
                        note: "Sky, Subject and Background are ready · \(download.installedSizeWords) on disk",
                        pill: "Ready") {
                HStack(spacing: Graphite.Metric.s) {
                    Button("Licenses…") { model.showMaskModelsLicences() }
                        .buttonStyle(.graphite(.secondary))
                        .fixedSize()
                        .help("Read the mask models’ licenses")
                    Button(model.isRemovingMaskModels ? "Removing…" : "Remove…") {
                        isConfirmingRemoval = true
                    }
                    .buttonStyle(.graphite(.secondary))
                    .fixedSize()
                    .disabled(model.isRemovingMaskModels)
                    .help("Remove the downloaded mask models and reclaim \(download.installedSizeWords)")
                }
            }
            SectionDivider()
            SettingsRow(title: "Included models",
                        note: model.maskModelsRemovalError ?? Self.modelsSummary) {
                EmptyView()
            }
        case .bundled:
            SettingsRow(title: "Included in this build",
                        note: "Sky, Subject and Background are ready",
                        pill: "Ready") {
                Button("Licenses…") { model.showMaskModelsLicences() }
                    .buttonStyle(.graphite(.secondary))
                    .fixedSize()
                    .help("Read the mask models’ licenses")
            }
            SectionDivider()
            SettingsRow(title: "Included models", note: Self.modelsSummary) {
                EmptyView()
            }
        case .notInstalled(let hasDownloadedFiles):
            if hasDownloadedFiles {
                SettingsRow(title: "Incomplete",
                            note: "Older or partial mask models are on disk. Download the full pack (\(download.sizeWords), non\u{2011}commercial use only) for Sky, Subject and Background, or remove the existing models.") {
                    HStack(spacing: Graphite.Metric.s) {
                        Button(model.isRemovingMaskModels ? "Removing…" : "Remove…") {
                            isConfirmingRemoval = true
                        }
                        .buttonStyle(.graphite(.secondary))
                        .fixedSize()
                        .disabled(model.isRemovingMaskModels)
                        .help("Remove the existing downloaded mask models from disk")
                        Button("Download…") { model.showMaskModels() }
                            .buttonStyle(.graphite(.secondary))
                            .fixedSize()
                            .help("Review licenses and download the full mask models pack in the background")
                    }
                }
                if let error = model.maskModelsRemovalError {
                    SectionDivider()
                    SettingsRow(title: "Removal failed", note: error) { EmptyView() }
                }
            } else {
                SettingsRow(title: "Not installed",
                            note: "Sky, Subject and Background use four optional models (\(download.sizeWords), non\u{2011}commercial use only). Person works with macOS Vision.") {
                    Button("Download…") { model.showMaskModels() }
                        .buttonStyle(.graphite(.secondary))
                        .fixedSize()
                        .help("Review licenses and download the mask models in the background")
                }
                if let error = model.maskModelsRemovalError {
                    SectionDivider()
                    SettingsRow(title: "Removal failed", note: error) { EmptyView() }
                }
            }
        case .unavailable(let why, let hasDownloadedFiles):
            SettingsRow(title: "Unavailable", note: why) {
                HStack(spacing: Graphite.Metric.s) {
                    Button("Licenses…") { model.showMaskModelsLicences() }
                        .buttonStyle(.graphite(.secondary))
                        .fixedSize()
                    if hasDownloadedFiles {
                        Button(model.isRemovingMaskModels ? "Removing…" : "Remove…") {
                            isConfirmingRemoval = true
                        }
                        .buttonStyle(.graphite(.secondary))
                        .fixedSize()
                        .disabled(model.isRemovingMaskModels)
                        .help("Remove the downloaded mask models from disk")
                    }
                }
            }
            if let error = model.maskModelsRemovalError {
                SectionDivider()
                SettingsRow(title: "Removal failed", note: error) { EmptyView() }
            }
        }
    }

    private func licencesRow(note: String) -> some View {
        SettingsRow(title: "Model licenses", note: note) {
            Button("Licenses…") { model.showMaskModelsLicences() }
                .buttonStyle(.graphite(.secondary))
                .fixedSize()
                .help("Read the mask models’ license texts")
        }
    }

    static func stepTitle(_ step: MaskModelPack.Step, sizeWords: String) -> String {
        switch step {
        case .downloading: "Downloading \(sizeWords)…"
        case .checking: "Checking the download…"
        case .unpacking, .done: "Installing mask models…"
        }
    }
}

struct ModelPackRunningRow: View {
    let title: String
    let step: MaskModelPack.Step
    let note: String
    let stop: () -> Void

    var body: some View {
        HStack(spacing: Graphite.Metric.inspectorPadding) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: Graphite.Metric.s) {
                    Text(verbatim: title)
                        .font(Graphite.Typeface.row)
                        .foregroundStyle(Graphite.text)
                    if case .downloading(let fraction) = step {
                        Text(verbatim: fraction.formatted(.percent.precision(.fractionLength(0))))
                            .font(Graphite.Typeface.small.monospacedDigit())
                            .foregroundStyle(Graphite.secondaryText)
                    }
                }
                switch step {
                case .downloading(let fraction):
                    ProgressView(value: fraction)
                        .progressViewStyle(.linear)
                case .checking, .unpacking, .done:
                    ProgressView()
                        .progressViewStyle(.linear)
                }
                Text(verbatim: note)
                    .font(Graphite.Typeface.small)
                    .foregroundStyle(Graphite.secondaryText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("Stop download", action: stop)
                .buttonStyle(.graphite(.secondary))
                .fixedSize()
                .help("Cancel the download and remove any temporary files")
        }
        .padding(.horizontal, Graphite.Metric.inspectorPadding)
        .padding(.vertical, 12)
        .frame(minHeight: 74)
    }
}

struct RemoveModelSettingsCard: View {
    @Binding var isConfirmingRemoval: Bool
    @Environment(RollModel.self) private var model

    private static let summary = "ObjectClear, made on Stable Diffusion XL and CLIP · non\u{2011}commercial use only"

    var body: some View {
        let download = model.removeModel
        VStack(spacing: 0) {
            switch download.phase {
            case .running(let step):
                ModelPackRunningRow(title: Self.stepTitle(step, sizeWords: download.sizeWords), step: step,
                                    note: "Downloading in the background. You can keep working while it installs.") { download.cancel() }
                SectionDivider()
                licencesRow
            case .failed(let why):
                SettingsRow(title: "Download failed", note: why) {
                    HStack(spacing: Graphite.Metric.s) {
                        Button("Dismiss") { download.clearOutcome() }
                            .buttonStyle(.graphite(.quiet))
                            .fixedSize()
                        Button("Try Again") { download.start() }
                            .buttonStyle(.graphite(.secondary))
                            .fixedSize()
                            .help("Fetch what is still missing: the parts that arrived whole are kept")
                    }
                }
                SectionDivider()
                licencesRow
            case .idle, .done:
                installedOrMissingBody(download: download, state: model.removeModelInstallState)
            }
        }
        .graphitePageCard()
    }

    @ViewBuilder private func installedOrMissingBody(download: RemoveModelDownload, state: RemoveModelInstallState) -> some View {
        switch state {
        case .downloaded:
            SettingsRow(title: "Installed", note: "Remove is ready · \(download.installedSizeWords) on disk", pill: "Ready") {
                HStack(spacing: Graphite.Metric.s) {
                    licencesButton
                    deleteButton(help: "Delete the downloaded model and reclaim \(download.installedSizeWords), and what was compiled of it")
                }
            }
            SectionDivider()
            SettingsRow(title: "Included model", note: model.removeModelRemovalError ?? Self.summary) { EmptyView() }
        case .bundled:
            SettingsRow(title: "Included in this build", note: "Remove is ready", pill: "Ready") { licencesButton }
            SectionDivider()
            SettingsRow(title: "Included model", note: Self.summary) { EmptyView() }
        case .notInstalled(let hasDownloadedFiles):
            if hasDownloadedFiles {
                SettingsRow(title: "Incomplete",
                            note: "Part of an older or unfinished model is on disk. Download the model (\(download.sizeWords), non\u{2011}commercial use only), or delete what is there.") {
                    HStack(spacing: Graphite.Metric.s) {
                        deleteButton(help: "Delete what is on disk of the downloaded model")
                        downloadButton
                    }
                }
            } else {
                SettingsRow(title: "Not installed",
                            note: "Remove draws what was behind an object with an optional model (\(download.sizeWords), non\u{2011}commercial use only).") {
                    downloadButton
                }
            }
            if let error = model.removeModelRemovalError {
                SectionDivider()
                SettingsRow(title: "Deleting failed", note: error) { EmptyView() }
            }
        }
    }

    private var downloadButton: some View {
        Button("Download…") { model.showRemoveModel() }
            .buttonStyle(.graphite(.secondary))
            .fixedSize()
            .help("Review the licenses and download Remove’s model in the background")
    }

    private var licencesButton: some View {
        Button("Licenses…") { model.showRemoveModelLicences() }
            .buttonStyle(.graphite(.secondary))
            .fixedSize()
            .help("Read the licenses of Remove’s model")
    }

    private func deleteButton(help: String) -> some View {
        Button(model.isRemovingRemoveModel ? "Deleting…" : "Delete…") { isConfirmingRemoval = true }
            .buttonStyle(.graphite(.secondary))
            .fixedSize()
            .disabled(!model.canRemoveRemoveModel)
            .help(model.removalRuns.busyFrames.isEmpty ? help : "A removal is being made with the model")
    }

    private var licencesRow: some View {
        SettingsRow(title: "Model licenses", note: Self.summary) { licencesButton }
    }

    static func stepTitle(_ step: MaskModelPack.Step, sizeWords: String) -> String {
        switch step {
        case .downloading: "Downloading \(sizeWords)…"
        case .checking: "Checking the download…"
        case .unpacking, .done: "Installing Remove’s model…"
        }
    }
}

struct DevelopMemoryCard: View {
    let settings: DevelopMemorySettings
    @Environment(\.settingsIsCompact) private var isCompact

    static let disabledNote = "Higher limits require at least 12 GB of memory"

    static func enabledNote(default amount: String) -> String {
        "More than the default \(amount) lets two frames decode at once; changes apply from the next develop"
    }

    static func amount(_ bytes: Int) -> String {
        let gigabytes = (Double(bytes >> 20) / 100).rounded() / 10
        return gigabytes.formatted(.number.precision(.fractionLength(0...1))) + " GB"
    }

    var body: some View {
        let selection = Binding(get: { settings.choice }, set: { settings.setChoice($0) })
        let defaultAmount = Self.amount(settings.defaultTarget)
        SettingsRow(title: "Memory while developing",
                    note: settings.hasExtraChoices ? Self.enabledNote(default: defaultAmount) : Self.disabledNote) {
            GraphiteSegmented(
                selection: selection,
                segments: settings.offeredChoices.map { choice in
                    .init(value: choice, title: choice == .default ? defaultAmount : choice.title,
                          help: Self.help(for: choice, defaultAmount: defaultAmount, hasExtraChoices: settings.hasExtraChoices))
                },
                size: .large,
                fillsWidth: true
            )
            .frame(width: max(84, CGFloat(settings.offeredChoices.count) * (isCompact ? 60 : 64)))
            .disabled(!settings.hasExtraChoices)
            .accessibilityLabel("Memory while developing")
        }
        .graphitePageCard()
    }

    private static func help(for choice: DevelopBudget.Choice, defaultAmount: String, hasExtraChoices: Bool) -> String {
        guard hasExtraChoices else { return disabledNote }
        switch choice {
        case .default: return "The default: keep the app under \(defaultAmount) while developing"
        case .gb3, .gb4, .gb6: return "Allow develops up to \(choice.title) so two frames can decode at once"
        }
    }
}

private struct UpdatesCard: View {
    let updates: UpdateController

    var body: some View {
        let channel = Binding(get: { updates.channel }, set: { updates.setChannel($0) })
        VStack(spacing: 0) {
            SettingsRow(title: About.versionText(), note: statusNote) {
                Button("Check for updates…") { updates.checkForUpdates() }
                    .buttonStyle(.graphite(.secondary))
                    .fixedSize()
                    .disabled(!updates.canCheckForUpdates)
            }
            SectionDivider()
            SettingsRow(title: "Check automatically",
                        note: "Look for new builds in the background") {
                InspectorSwitch(title: "Check for updates automatically", isOn: updates.automaticallyChecksForUpdates,
                                help: "Automatically check for Argent updates in the background") {
                    updates.setAutomaticallyChecksForUpdates(!updates.automaticallyChecksForUpdates)
                }
                .disabled(!updates.isAvailable)
            }
            SectionDivider()
            SettingsRow(title: "Download automatically",
                        note: "Download new builds in the background and install on quit") {
                InspectorSwitch(title: "Download updates automatically", isOn: updates.automaticallyDownloadsUpdates,
                                help: "Download updates automatically when available") {
                    updates.setAutomaticallyDownloadsUpdates(!updates.automaticallyDownloadsUpdates)
                }
                .disabled(!updates.isAvailable || !updates.allowsAutomaticUpdates)
            }
            SectionDivider()
            SettingsRow(title: "Channel", note: updates.channelNote) {
                GraphiteSegmented(
                    selection: channel,
                    segments: UpdateChannel.allCases.map { item in
                        .init(value: item, title: item.title, help: item.note)
                    },
                    size: .large,
                    fillsWidth: true
                )
                .frame(width: 196)
                .accessibilityLabel("Update channel")
            }
        }
        .graphitePageCard()
    }

    private var statusNote: String {
        guard updates.isAvailable else { return "Automatic updates are inactive in development builds" }
        guard let last = updates.lastUpdateCheckDate else { return "Not checked yet" }
        return "Last checked \(last.formatted(date: .abbreviated, time: .shortened))"
    }
}

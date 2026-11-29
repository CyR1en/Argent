import AppKit
import ArgentCore
import ArgentRoll
import SwiftUI

/// The Stock Builder's panel, in the inspector's column beside the photograph (`StockBuilderStage`) as the Adjust inspector is
/// beside a frame, and made of the same parts: under its heading the stock itself, a canister in its colour with its name and
/// what it is like; the film it starts from; its Tone, Color, Grain and Halation as sections that fold, one open at a time,
/// each saying closed what it changes; and at its foot Reset and Save.
///
/// Every slider is the inspector's own row (`ManualAdjustmentRow`): a double-click resets it, its value scrubs and can be
/// typed, and the arrows step it. The values read as the Adjust inspector's do, from zero either way or as an amount
/// (`StockBuilderControl`).
struct StockBuilderPanel: View {
    @Bindable var session: StockBuilderSession
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Save's presses. A value still being typed in a row is not in the recipe yet: each press asks the rows for it
    /// (`ValueEntryCommit`), and the save begins once they have answered.
    @State private var saveRequests = 0

    var body: some View {
        let panel = RoundedRectangle(cornerRadius: Graphite.Metric.workspaceRadius, style: .continuous)
        VStack(spacing: 0) {
            StockBuilderIdentity(session: session)
                .padding(.horizontal, Graphite.Metric.adjustPadding)
                .padding(.top, 16)
                .padding(.bottom, 16)
            ScrollView {
                VStack(spacing: 0) {
                    SectionDivider()
                    film
                        .padding(.horizontal, Graphite.Metric.adjustPadding)
                        .padding(.vertical, 12)
                    ForEach(session.sections, id: \.self) { section in
                        VStack(spacing: 0) {
                            SectionDivider()
                            StockBuilderSectionHeader(session: session, section: section)
                            if session.openSection == section {
                                editor(for: section)
                                    .padding(.horizontal, Graphite.Metric.adjustPadding)
                                    .padding(.top, 6)
                                    .padding(.bottom, 12)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .transition(.opacity)
                            }
                        }
                    }
                }
            }
            .scrollIndicators(.automatic)
            .scrollBounceBehavior(.basedOnSize)
            .disabled(session.isSaving)
            SectionDivider()
            footer
        }
        .frame(width: Graphite.Metric.inspectorPanelWidth)
        // The Adjust inspector's own surface, so the two panels are one to the eye.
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
                panel.strokeBorder(Graphite.strongBorder, lineWidth: 1).allowsHitTesting(false)
            }
        }
        .environment(\.isOnGlass, true)
        .environment(\.valueEntryCommit, ValueEntryCommit(requests: saveRequests, rejected: { [session] in session.holdSave() }))
        // The rows take what is typed in them in the update the request comes in; this begins once that update is over.
        .task(id: saveRequests) {
            if saveRequests > 0 { session.save() }
        }
        .foregroundStyle(Graphite.text)
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: session.openSection)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(session.title)
        .confirmationDialog("Discard this stock?", isPresented: $session.isAskingToDiscard) {
            Button("Discard", role: .destructive) { session.discard() }
            Button("Keep Mixing", role: .cancel) {}
        } message: {
            Text(session.isEditing ? "The changes you made here are not saved." : "The stock you mixed here is not saved.")
        }
    }

    // MARK: The film

    /// What the stock starts from, and the speed on its box.
    private var film: some View {
        VStack(alignment: .leading, spacing: Graphite.Metric.s) {
            row("Base") {
                OutputMenu(title: "Base", selection: Binding(get: { session.recipe.base }, set: { session.changeBase($0) }),
                           options: baseOptions, name: baseName,
                           help: session.isBaked ? "A stock baked from a frame keeps that frame’s film."
                               : "The film this stock starts from: its curves and colour, and its own grain and halation.")
                    .disabled(session.isBaked)
            }
            StockBuilderBoxSpeed(session: session)
            if session.isBaked {
                note("Baked from the frame’s look. Its masks, lens corrections and Auto’s local tone stay with the frame.")
            }
        }
    }

    private var baseOptions: [CustomStockSpec.Base] {
        [.neutral, .monochrome] + session.baseChoices.map { .derived(stockID: $0.id) } + (session.isBaseMissing ? [session.recipe.base] : [])
    }

    private func baseName(_ base: CustomStockSpec.Base) -> String {
        switch base {
        case .neutral: "Neutral"
        case .monochrome: "Monochrome"
        case .derived(let id): session.stocks.first { $0.id == id }?.displayName ?? "Missing"
        }
    }

    private func row(_ title: String, @ViewBuilder control: () -> some View) -> some View {
        StockBuilderFilmRow(title: title, control: control)
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .font(Graphite.Typeface.small)
            .foregroundStyle(Graphite.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(RoundedRectangle(cornerRadius: Graphite.Metric.actionRadius, style: .continuous).fill(Graphite.ink(0.05)))
    }

    // MARK: Sections

    @ViewBuilder private func editor(for section: StockBuilderSession.Section) -> some View {
        switch section {
        case .tone: tone
        case .color: color
        case .grain: grain
        case .halation: halation
        case .monochrome: monochrome
        }
    }

    private func rows(_ controls: [StockBuilderControl]) -> some View {
        VStack(spacing: 10) {
            ForEach(controls, id: \.self) { StockBuilderRow(session: session, control: $0) }
        }
    }

    private var tone: some View {
        VStack(alignment: .leading, spacing: 10) {
            rows([.contrast, .shadowToe, .highlightShoulder])
            InspectorGroup(title: "Curve", summary: curveSummary, isOpen: session.isCurveShown,
                           toggle: { session.isCurveShown.toggle() }) {
                StockBuilderCurve(session: session)
            }
        }
    }

    private var curveSummary: String {
        let shaped = ToneCurves.Channel.allCases.filter { session.curves.curve(for: $0).hasEffect }
        if shaped.isEmpty { return "Linear" }
        return shaped.count == 1 ? shaped[0].title : "\(shaped.count) channels"
    }

    private var color: some View {
        VStack(alignment: .leading, spacing: 10) {
            rows([.warmth, .tint, .saturation, .vibrance])
            InspectorGroup(title: "Split tone", summary: splitSummary, isOpen: session.isSplitToneShown,
                           toggle: { session.isSplitToneShown.toggle() }) {
                VStack(spacing: 10) {
                    GraphiteSegmented(selection: $session.splitZone, segments: StockBuilderControl.Zone.allCases.map { zone in
                        .init(value: zone, title: zone.title, help: "Colour the \(zone.rawValue).")
                    }, fillsWidth: true)
                    rows([.splitHue(session.splitZone), .splitStrength(session.splitZone)])
                }
            }
            InspectorGroup(title: "Color mixer", summary: mixerSummary, isOpen: session.isMixerShown,
                           toggle: { session.isMixerShown.toggle() }) {
                VStack(spacing: 10) {
                    HStack(spacing: 0) {
                        ForEach(CustomStockSpec.Hue.allCases, id: \.self) { hue in
                            StockBuilderHueDot(hue: hue, isChosen: session.mixerHue == hue,
                                               isMoved: session.recipe.colorShift[hue] != nil) { session.mixerHue = hue }
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Hue to mix")
                    rows([.mixerHue(session.mixerHue), .mixerSaturation(session.mixerHue)])
                }
            }
        }
    }

    private var splitSummary: String {
        let toned = StockBuilderControl.Zone.allCases.filter { session.recipe.splitTone[$0].strength > 0 }
        if toned.isEmpty { return "No changes" }
        return toned.count == 1 ? toned[0].title : "\(toned.count) ranges"
    }

    private var mixerSummary: String {
        let moved = CustomStockSpec.Hue.allCases.filter { session.recipe.colorShift[$0] != nil }
        if moved.isEmpty { return "No changes" }
        return moved.count == 1 ? moved[0].rawValue.capitalized : "\(moved.count) hues"
    }

    private var grain: some View {
        VStack(alignment: .leading, spacing: 10) {
            row("Grain") {
                OutputMenu(title: "Grain", selection: $session.recipe.grain.preset, options: session.grainChoices,
                           name: { session.grainTitle($0) },
                           help: "The grain’s size. Silver is one grain for all three layers, as a monochrome film’s is.")
            }
            if session.recipe.grain.preset != .none {
                rows([.grainStrength, .grainShadowBias])
            }
        }
    }

    private var halation: some View {
        VStack(alignment: .leading, spacing: 10) {
            InspectorSectionHeader(title: "Glow round highlights") {
                InspectorSwitch(title: "Halation", isOn: session.recipe.halation.enabled,
                                help: "Light spreading round the brightest parts of the frame, as it does in film without an anti-halation layer.") {
                    session.recipe.halation.enabled.toggle()
                }
            }
            if session.recipe.halation.enabled {
                rows([.halationStrength, .halationGreenShare, .halationRadius])
            }
        }
    }

    private var monochrome: some View {
        VStack(alignment: .leading, spacing: 10) {
            InspectorSectionHeader(title: "Channel mix")
            rows((0..<3).map { .monochromeMix($0) })
            InspectorSectionHeader(title: "Paper tone")
                .padding(.top, AdjustRowMetric.rowSpacing)
            rows((0..<3).map { .paperTone($0) })
        }
    }

    // MARK: The foot

    private var footer: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let failure = session.saveError {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle").font(.system(size: 11)).accessibilityHidden(true)
                    Text(verbatim: failure).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                .font(Graphite.Typeface.small)
                .foregroundStyle(Graphite.text)
                .padding(.horizontal, Graphite.Metric.adjustPadding)
                .padding(.top, 10)
                .accessibilityElement(children: .combine)
            }
            // Why Save waits, once there is something to save.
            if session.saveError == nil, session.isChanged, !session.isSaving, let obstacle = session.saveObstacle {
                Text(verbatim: obstacle)
                    .font(Graphite.Typeface.small)
                    .foregroundStyle(Graphite.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Graphite.Metric.adjustPadding)
                    .padding(.top, 10)
                    .transition(.opacity)
            }
            HStack(spacing: Graphite.Metric.s) {
                Button("Reset") { session.resetAll() }
                    .buttonStyle(PanelActionButtonStyle(isPrimary: false))
                    .fixedSize()
                    .disabled(!session.isChanged || session.isSaving)
                    .help(session.isEditing ? "Put the stock back as it was saved." : "Put the stock back as the builder opened on it.")
                Button {
                    session.prepareToSave()
                    saveRequests += 1
                } label: {
                    // One line for the two, so the words change in place as a save begins.
                    RollingText(text: session.isSaving ? "Saving…" : session.isEditing ? "Save changes" : "Save stock")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(PanelActionButtonStyle())
                .keyboardShortcut("s", modifiers: .command)
                .disabled(!session.canSave)
                .help(session.saveObstacle ?? "Save the stock to your shelf, beside the built-in ones (⌘S).")
            }
            .padding(.horizontal, Graphite.Metric.adjustPadding)
            .padding(.top, Graphite.Metric.m)
            .padding(.bottom, Graphite.Metric.adjustPadding)
        }
    }
}

// MARK: - The stock itself

/// The stock being made, at the head of its panel: a canister in its colour, which a click changes, beside its name in the
/// stock names' own face and a line on what it is like, as the stock panel says of the built-in ones.
private struct StockBuilderIdentity: View {
    @Bindable var session: StockBuilderSession
    @FocusState private var focus: Field?
    @State private var showsColors = false
    @State private var isOverCanister = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Field { case name, character }

    /// The canisters' own colours (`FilmCanister`), for a stock's to be chosen among before any other.
    private static let colors: [(name: String, rgb: [Float])] = [
        ("Sand", [0.85, 0.72, 0.48]), ("Gold", [0.90, 0.70, 0.36]), ("Amber", [0.89, 0.62, 0.31]), ("Clay", [0.80, 0.63, 0.52]),
        ("Rose", [0.74, 0.52, 0.52]), ("Wine", [0.73, 0.42, 0.46]), ("Olive", [0.73, 0.75, 0.54]), ("Fern", [0.51, 0.69, 0.55]),
        ("Teal", [0.29, 0.49, 0.55]), ("Sky", [0.53, 0.65, 0.73]), ("Steel", [0.44, 0.55, 0.70]), ("Silver", [0.62, 0.62, 0.62]),
    ]

    var body: some View {
        HStack(alignment: .top, spacing: Graphite.Metric.m) {
            canister
            VStack(alignment: .leading, spacing: 2) {
                // The panel's title is the stock's name, written where it is read: "New stock" until it has one.
                HStack(spacing: Graphite.Metric.s) {
                    // No title, which a plain field shows as its prompt. A prompt of the field's own in this face is set above
                    // the line a name is written on, and loses its top to the field's edge: this one is drawn where the name is.
                    TextField("", text: $session.name)
                        .textFieldStyle(.plain)
                        .font(DisplayFace.font(size: 19, face: "SemiBold"))
                        .foregroundStyle(Graphite.text)
                        .overlay(alignment: .leading) {
                            if session.name.isEmpty {
                                Text(verbatim: session.title)
                                    .font(DisplayFace.font(size: 19, face: "SemiBold"))
                                    .foregroundStyle(Graphite.tertiaryText)
                                    .lineLimit(1)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                        }
                        .focused($focus, equals: .name)
                        .onSubmit { focus = nil }
                        .accessibilityLabel("Stock name")
                        .help("The stock’s name on your shelf. Click to write it.")
                    CloseButton(help: "Close the Stock Builder") { session.close() }
                        // Escape anywhere in the builder, as a panel's close does; an open pop-up takes it first. It is a key of
                        // its own and not the button's: where the Custom box speed's field is up it puts the menu back, which a
                        // click on the button does not wait for (`StockBuilderSession.escape`).
                        .background {
                            Button("Close the Stock Builder") { session.escape() }
                                .keyboardShortcut(.cancelAction)
                                .buttonStyle(.plain)
                                .opacity(0)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                        .padding(.trailing, -6)
                        .disabled(session.isSaving)
                }
                .frame(height: 24)
                TextField("Description", text: $session.recipe.characterLine,
                          prompt: Text("What is it like?").foregroundStyle(Graphite.tertiaryText))
                    .textFieldStyle(.plain)
                    .font(Graphite.Typeface.small)
                    .foregroundStyle(Graphite.secondaryText)
                    .focused($focus, equals: .character)
                    .onSubmit { focus = nil }
                    .accessibilityLabel("Description")
                    .help("A line on the stock’s character, shown with it on your shelf: “Warm skin, soft highlights”.")
                // The line the two are written on, lit while one of them has the keyboard.
                (focus == nil ? Graphite.hairline : Graphite.selection.opacity(0.7))
                    .frame(height: 1)
                    .padding(.top, 5)
                    .animation(reduceMotion ? nil : Graphite.Motion.quick, value: focus)
                    .accessibilityHidden(true)
            }
        }
        .disabled(session.isSaving)
    }

    private var canister: some View {
        Button {
            showsColors.toggle()
        } label: {
            FilmCanister(stockID: nil, canisterColor: session.canisterColor, scale: 2.6)
                .shadow(color: .black.opacity(0.35), radius: isOverCanister ? 5 : 3, y: isOverCanister ? 2 : 1)
                .scaleEffect(isOverCanister && !reduceMotion ? 1.05 : 1)
                .animation(reduceMotion ? nil : Graphite.Motion.swell, value: isOverCanister)
        }
        .buttonStyle(MaskPressStyle())
        .onHover { isOverCanister = $0 }
        .help("The canister’s colour, which marks the stock on your shelf. Click to change it.")
        .accessibilityLabel("Canister color")
        .popover(isPresented: $showsColors, arrowEdge: .leading) { swatches }
    }

    private var swatches: some View {
        VStack(alignment: .leading, spacing: Graphite.Metric.m) {
            Text("Canister color")
                .font(Graphite.Typeface.small)
                .foregroundStyle(Graphite.secondaryText)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(26), spacing: 8), count: 6), spacing: 8) {
                ForEach(Self.colors, id: \.name) { color in
                    let isChosen = session.recipe.canisterColor == color.rgb
                    Button {
                        session.recipe.canisterColor = color.rgb
                    } label: {
                        Circle()
                            .fill(Color(.sRGB, red: Double(color.rgb[0]), green: Double(color.rgb[1]), blue: Double(color.rgb[2])))
                            .frame(width: 20, height: 20)
                            .overlay { Circle().strokeBorder(.black.opacity(0.2), lineWidth: 0.5) }
                            .padding(3)
                            .overlay { Circle().strokeBorder(Graphite.selection.opacity(isChosen ? 0.9 : 0), lineWidth: 1.5) }
                            .contentShape(Circle())
                    }
                    .buttonStyle(MaskPressStyle())
                    .help(color.name)
                    .accessibilityLabel(color.name)
                    .accessibilityAddTraits(isChosen ? .isSelected : [])
                }
            }
            SectionDivider()
            ColorPicker("Another color", selection: Binding(get: {
                let color = session.canisterColor
                return Color(.sRGB, red: Double(color.red), green: Double(color.green), blue: Double(color.blue))
            }, set: { chosen in
                guard let rgb = NSColor(chosen).usingColorSpace(.sRGB) else { return }
                session.recipe.canisterColor = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent].map { Float(min(max($0, 0), 1)) }
            }), supportsOpacity: false)
            .font(Graphite.Typeface.label)
        }
        .padding(14)
        .foregroundStyle(Graphite.text)
        .frame(width: 232)
    }
}

// MARK: - Parts

/// A section's head, as the Adjust inspector's are (`AdjustSectionHeader`): its symbol, its name, what it changes, and a
/// chevron. A right-click resets the section.
private struct StockBuilderSectionHeader: View {
    let session: StockBuilderSession
    let section: StockBuilderSession.Section
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isOpen = session.openSection == section
        let count = session.changeCount(in: section), summary = session.summary(of: section)
        Button {
            session.openSection = isOpen ? nil : section
        } label: {
            HStack(spacing: 8) {
                Image(systemName: section.symbol)
                    .font(.system(size: 13, weight: isOpen ? .medium : .regular))
                    .frame(width: 23, height: 23)
                    .foregroundStyle(isOpen ? Graphite.selection : Graphite.secondaryText)
                    .background {
                        if isOpen { RoundedRectangle(cornerRadius: 5).fill(Graphite.selection.opacity(0.12)) }
                    }
                    .accessibilityHidden(true)
                Text(verbatim: section.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Graphite.text)
                Spacer(minLength: 4)
                Text(verbatim: summary)
                    .font(Graphite.Typeface.caption.monospacedDigit())
                    .foregroundStyle(count > 0 ? Graphite.selection : Graphite.secondaryText)
                    .lineLimit(1)
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
                    .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isOpen)
                    .frame(width: 10)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, Graphite.Metric.adjustPadding)
            .frame(height: 40)
            .contentShape(Rectangle())
            .background(isOpen ? Graphite.ink(0.025) : .clear)
        }
        .buttonStyle(InspectorQuietStyle(radius: 0))
        .contextMenu(entries: { [MenuEntry.action("stock.section.reset", "Reset \(section.title)", isEnabled: count > 0) { session.reset(section) }] })
        .accessibilityLabel(section.title)
        .accessibilityValue("\(isOpen ? "Expanded" : "Collapsed"). \(summary)")
        .accessibilityHint(isOpen ? "Collapses this section." : "Expands this section.")
        .help(section.help)
    }
}

/// One of the builder's sliders, as the inspector's row: bound to the recipe through the control's own reading of it.
private struct StockBuilderRow: View {
    let session: StockBuilderSession
    let control: StockBuilderControl

    var body: some View {
        ManualAdjustmentRow(spec: session.slider(for: control), help: control.help,
                            value: Binding(get: { session.value(of: control) }, set: { session.set(control, to: $0) }),
                            snapshot: session.recipe, beginGesture: {}, endGesture: {})
            .equatable()
            .id(control)
    }
}

/// The stock's tone curves: the four channels as the Curve tab's dots, and the graph they shape, between its step wedges.
private struct StockBuilderCurve: View {
    @Bindable var session: StockBuilderSession

    private static let wedgeGap: CGFloat = 4

    var body: some View {
        let curves = session.curves
        VStack(alignment: .leading, spacing: Graphite.Metric.s) {
            HStack(spacing: 2) {
                ForEach(ToneCurves.Channel.allCases, id: \.self) { channel in
                    CurveChannelDot(channel: channel, isChosen: channel == session.curveChannel,
                                    isShaped: !curves.curve(for: channel).isIdentity) {
                        session.curveChannel = channel
                        session.curvePoint = -1
                    }
                }
                Spacer(minLength: Graphite.Metric.s)
                Button {
                    session.recipe.toneCurve = nil
                    session.curvePoint = -1
                } label: {
                    Text("Reset")
                        .font(Graphite.Typeface.caption)
                        .padding(.horizontal, 5)
                        .frame(height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(InspectorQuietStyle())
                .disabled(session.recipe.toneCurve == nil)
                .help("Make all four curves straight again.")
                .accessibilityLabel("Reset curves")
            }
            VStack(alignment: .leading, spacing: Self.wedgeGap) {
                HStack(alignment: .top, spacing: Self.wedgeGap) {
                    StepWedge(direction: .bottomToTop)
                        .frame(width: StepWedge.thickness)
                        .padding(.vertical, 5)
                    CurveGraph(curve: Binding(get: { session.curves.curve(for: session.curveChannel) }, set: { session.setCurve($0) }),
                               selectedPoint: $session.curvePoint, channel: $session.curveChannel, version: curves.version,
                               pointMode: true, histogram: [], onEditingChanged: { _ in })
                        .aspectRatio(1, contentMode: .fit)
                }
                .fixedSize(horizontal: false, vertical: true)
                StepWedge(direction: .leftToRight)
                    .frame(height: StepWedge.thickness)
                    .padding(.leading, StepWedge.thickness + Self.wedgeGap + 5)
                    .padding(.trailing, 5)
            }
        }
    }
}

/// One of the colour mixer's six hues: a dot of the hue on a small face, lifted for the one chosen, with a mark at its corner
/// once that hue is moved, as a shaped curve's channel has (`CurveChannelDot`).
private struct StockBuilderHueDot: View {
    let hue: CustomStockSpec.Hue
    let isChosen: Bool
    let isMoved: Bool
    let action: () -> Void
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Graphite.Metric.segmentRadius, style: .continuous)
        Button(action: action) {
            Circle()
                .fill(OklabHue.color(hue.center))
                .frame(width: 12, height: 12)
                .frame(width: 30, height: 26)
                .background(shape.fill(Graphite.ink(isChosen ? 0.13 : isHovered ? 0.06 : 0)))
                .overlay(alignment: .topTrailing) {
                    Circle()
                        .fill(Graphite.selection)
                        .frame(width: 4, height: 4)
                        .padding(3)
                        .opacity(isMoved ? 1 : 0)
                }
                .contentShape(shape)
        }
        .buttonStyle(MaskPressStyle())
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isHovered)
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isChosen)
        .help("\(hue.rawValue.capitalized)s: turn their hue or change their saturation.")
        .accessibilityLabel("\(hue.rawValue.capitalized)s")
        .accessibilityValue(isMoved ? "Changed" : "")
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}

/// A line of the panel's film rows: its name in a column of its own, and its control filling the rest.
private struct StockBuilderFilmRow<Control: View>: View {
    static var labelWidth: CGFloat { 84 }

    let title: String
    @ViewBuilder let control: Control

    var body: some View {
        HStack(spacing: 0) {
            Text(title)
                .font(Graphite.Typeface.label)
                .foregroundStyle(Graphite.text)
                .frame(width: Self.labelWidth, alignment: .leading)
                .accessibilityHidden(true)
            control
                .frame(maxWidth: .infinity)
        }
        .frame(minHeight: Graphite.Metric.controlHeight)
    }
}

/// The speed on the stock's box: the speeds a box carries in a menu, and Custom…, which turns the menu's face into a field for
/// any speed a recipe may have. What is typed there is taken at Return, when the field loses the keyboard, and when Save asks
/// for it (`ValueEntryCommit`). A text that is no speed stays in the field with why under it, and holds that save; Escape puts
/// the menu back with the speed as it was, and so do another base and Reset, which give the recipe a speed of their own
/// (`StockBuilderSession.isEnteringBoxSpeed`).
private struct StockBuilderBoxSpeed: View {
    @Bindable var session: StockBuilderSession
    @Environment(\.valueEntryCommit) private var entryCommit
    @Environment(\.colorSchemeContrast) private var contrast
    @FocusState private var isTyping: Bool
    @State private var text = ""
    @State private var isRefused = false

    private enum Choice: Hashable { case speed(Float), custom }

    private static let help = "The speed printed on the box, which Rated at counts its stops from."

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            StockBuilderFilmRow(title: "Box speed") {
                if session.isEnteringBoxSpeed { field } else { menu }
            }
            if session.isEnteringBoxSpeed, isRefused {
                Text(verbatim: StockBuilderSession.boxSpeedLimits)
                    .font(Graphite.Typeface.caption)
                    .foregroundStyle(Graphite.secondaryText)
                    .padding(.leading, StockBuilderFilmRow<EmptyView>.labelWidth)
            }
        }
        .onChange(of: isTyping) { _, typing in
            if !typing, session.isEnteringBoxSpeed { commit() }
        }
        // Save is about to read the recipe: the speed typed here is part of it, or is refused.
        .onChange(of: entryCommit.requests) {
            guard session.isEnteringBoxSpeed else { return }
            commit()
            if session.isEnteringBoxSpeed { entryCommit.rejected?() }
        }
        .onDisappear { leave() }
    }

    private var menu: some View {
        OutputMenu(title: "Box speed",
                   selection: Binding(get: { Choice.speed(session.recipe.boxSpeed) }, set: { choose($0) }),
                   options: session.boxSpeeds.map(Choice.speed) + [.custom], name: name,
                   help: Self.help + " Custom takes any speed from ISO 50 to 3200.", dividerBefore: .custom)
    }

    private var field: some View {
        let shape = RoundedRectangle(cornerRadius: Graphite.Metric.controlRadius, style: .continuous)
        return HStack(spacing: 6) {
            Text(verbatim: "ISO")
                .font(Graphite.Typeface.label)
                .foregroundStyle(Graphite.secondaryText)
                .accessibilityHidden(true)
            TextField("Custom box speed", text: $text, prompt: Text(verbatim: "50–3200").foregroundStyle(Graphite.tertiaryText))
                .textFieldStyle(.plain)
                .font(Graphite.Typeface.number)
                .foregroundStyle(Graphite.text)
                .focused($isTyping)
                .onSubmit { commit() }
                .onExitCommand { leave() }
                .accessibilityLabel("Custom box speed")
                .accessibilityHint(StockBuilderSession.boxSpeedLimits)
                .help(StockBuilderSession.boxSpeedLimits + " " + Self.help + " Escape keeps the speed as it was.")
        }
        .padding(.horizontal, 12)
        .frame(minHeight: Graphite.Metric.controlHeight)
        .background(shape.fill(isTyping ? Graphite.control : Graphite.ink(0.05)))
        .overlay {
            shape.strokeBorder(isTyping ? Graphite.selection.opacity(0.7)
                               : contrast == .increased ? Graphite.strongBorder : Graphite.border, lineWidth: 1)
        }
        // The field is made with the keyboard in it, and the speed as it is selected to type over.
        .onAppear { isTyping = true }
    }

    private func name(_ choice: Choice) -> String {
        switch choice {
        case .speed(let speed): "ISO \(speed.formatted(.number.grouping(.never)))"
        case .custom: "Custom…"
        }
    }

    private func choose(_ choice: Choice) {
        switch choice {
        case .speed(let speed): session.recipe.boxSpeed = speed
        case .custom:
            text = session.recipe.boxSpeed.formatted(.number.grouping(.never))
            isRefused = false
            session.isEnteringBoxSpeed = true
        }
    }

    private func commit() {
        if session.setBoxSpeed(typed: text) { leave() } else { isRefused = true }
    }

    private func leave() {
        guard session.isEnteringBoxSpeed else { return }
        session.isEnteringBoxSpeed = false
        isRefused = false
    }
}

import ArgentCore
import ArgentRoll
import SwiftUI

/// The Adjust inspector's Lens page: the lens the file names, what it was taken at and where Distortion comes from, on one
/// plate; then Distortion, its switch on its heading and its Amount under it; Defringe, each colour's Amount over the range
/// of hues it takes, one track with two handles; and Vignetting. Each under its heading and none folded: the page is the
/// lens's alone. Its Reset is the foot's (`InspectorMenus.resetMenu`).
struct LensAdjustmentsView: View {
    let frame: Frame
    @Environment(RollModel.self) private var model
    var file: LensFile? = nil

    /// The lens's name and what the frame was taken at, each a line of its own: the two together wrap in the column.
    static func lensLines(_ file: LensFile) -> (name: String, takenAt: String?) {
        (file.metadata?.lensModel ?? "No lens named in the file", file.metadata?.takenAt)
    }

    static func distortionLine(_ file: LensFile, settings: LensSettings) -> String {
        let availability = LensResolver.availability(file)
        if case .file = availability.distortion,
           case .none(let reason) = LensResolver.resolve(file, settings: settings).status.distortion {
            return "Distortion, " + reason
        }
        return availability.distortionLine
    }

    var body: some View {
        // Until the file's record is read the plate's lines stay blank: they state nothing they do not know, and the plate
        // keeps the height it will have when they do.
        let settings = model.lensSettings(for: frame)
        let availability = file.map(LensResolver.availability)
        let hasCurve = if case .file = availability?.distortion { true } else { false }
        let lens = file.map(Self.lensLines) ?? (name: " ", takenAt: " ")
        VStack(alignment: .leading, spacing: 0) {
            LensPlate(name: lens.name, takenAt: lens.takenAt, distortion: file.map { Self.distortionLine($0, settings: settings) } ?? " ")
            InspectorSectionHeader(title: "Distortion") {
                InspectorSwitch(title: "Distortion", isOn: settings.distortion.isOn, help: "Correct distortion using the curve from this file.") {
                    model.setDistortion(!model.lensSettings(for: frame).distortion.isOn, for: frame)
                }
                .disabled(!hasCurve)
            }
            // Edits' Distortion line is the switch's: the Amount under it waits for it.
            .revealsEdit(.distortion)
            .padding(.top, AdjustRowMetric.sectionSpacing)
            .padding(.bottom, AdjustRowMetric.rowSpacing)
            LensAmountRow(frame: frame, control: .distortion, offersDistortionSwitch: true)
                .disabled(!settings.distortion.isOn || !hasCurve)
            InspectorSectionHeader(title: "Defringe") {
                AutoDefringeSlot(frame: frame).id(frame.url)
            }
            .padding(.top, AdjustRowMetric.sectionSpacing)
            .padding(.bottom, AdjustRowMetric.rowSpacing)
            LensAmountRow(frame: frame, control: .purpleAmount, offersDistortionSwitch: false)
            LensHueRow(frame: frame, title: "Purple Hue", low: .purpleHueLow, high: .purpleHueHigh)
                .padding(.top, AdjustRowMetric.rowSpacing)
            LensAmountRow(frame: frame, control: .greenAmount, offersDistortionSwitch: false)
                .padding(.top, AdjustRowMetric.pairSpacing)
            LensHueRow(frame: frame, title: "Green Hue", low: .greenHueLow, high: .greenHueHigh)
                .padding(.top, AdjustRowMetric.rowSpacing)
            InspectorSectionHeader(title: "Vignetting")
                .padding(.top, AdjustRowMetric.sectionSpacing)
                .padding(.bottom, AdjustRowMetric.rowSpacing)
            LensAmountRow(frame: frame, control: .vignette, offersDistortionSwitch: false)
            // Midpoint places a vignette, and waits for one.
            LensAmountRow(frame: frame, control: .vignetteMidpoint, offersDistortionSwitch: false)
                .disabled(settings.vignetting.amount == 0)
                .padding(.top, AdjustRowMetric.rowSpacing)
        }
        .disabled(!model.canAdjust(frame))

    }
}

/// Which fringes a measurement found. Never neither: a suggestion with both amounts at 0 found nothing.
enum FoundFringes: Equatable, Sendable {
    case purple, green, both

    init?(_ suggestion: LensSettings.Defringe) {
        switch (suggestion.purpleAmount > 0, suggestion.greenAmount > 0) {
        case (true, true): self = .both
        case (true, false): self = .purple
        case (false, true): self = .green
        case (false, false): return nil
        }
    }
}

/// What an Auto Defringe run came to, as the heading says it.
enum AutoDefringeOutcome: Equatable, Sendable {
    /// Measured and set, one undo step; or the settings were already exactly this.
    case found(FoundFringes)
    /// The settings are kept.
    case nothingFound
    /// The lens changed or a drag was under way meanwhile; nothing was set.
    case superseded
    /// Another file stands where the raw, or a raw its merge was made from, stood at the press; nothing was set.
    case photoChanged
    case failed

    var symbol: String { line.symbol }
    var text: String { line.text }

    private var line: (symbol: String, text: String) {
        switch self {
        case .found(.both): ("checkmark", "Purple and green found")
        case .found(.purple): ("checkmark", "Purple fringing found")
        case .found(.green): ("checkmark", "Green fringing found")
        case .nothingFound: ("circle", "No fringing found")
        case .superseded: ("arrow.clockwise", "Lens changed. Try again.")
        case .photoChanged: ("arrow.clockwise", "Photo changed. Try again.")
        case .failed: ("exclamationmark.triangle", "Couldn’t analyze this photo")
        }
    }
}

/// Where Auto Defringe stands in the heading's slot.
enum AutoDefringePhase: Equatable {
    case idle
    /// The lens settings the measurement was asked with and the frame's files as they were at the press, both of which the
    /// frame must still have when it is done.
    case measuring(LensSettings, FrameSourceRequest)
    case finished(AutoDefringeOutcome)

    /// Long enough to read the longest line, short enough that the button is soon back for another try.
    static let resultDuration: Duration = .seconds(3.5)
}

/// Auto Defringe, on the Defringe heading: one slot that is the button, then the wait, then what the run came to, each in
/// the place of the last, so nothing under the heading moves. What it came to goes by itself, so VoiceOver is told it too.
private struct AutoDefringeSlot: View {
    let frame: Frame
    @Environment(RollModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase = AutoDefringePhase.idle

    var body: some View {
        ZStack(alignment: .trailing) {
            if phase == .idle {
                Button {
                    phase = .measuring(model.lensSettings(for: frame), model.pictureSource(for: frame))
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 10.5, weight: .regular))
                            .foregroundStyle(Graphite.secondaryText)
                            .accessibilityHidden(true)
                        Text("Auto")
                    }
                }
                .buttonStyle(InspectorButtonStyle(kind: .small))
                .accessibilityLabel("Auto Defringe")
                .help("Measure purple and green fringes at full size and set both amounts and hue ranges. If none are detected, keep the current settings.")
                .disabled(model.films == nil)
                .transition(.opacity)
            } else {
                // One label for the wait and what it came to, so its spinner gives way to the symbol in place.
                let outcome: AutoDefringeOutcome? = if case .finished(let said) = phase { said } else { nil }
                StatusLabel(symbol: outcome?.symbol ?? "checkmark", text: outcome?.text ?? "Analyzing…",
                            isBusy: outcome == nil, isCompact: true)
                    .transition(.opacity)
            }
        }
        // The button is taller than the heading it stands on, as the custom ratio's Apply is on Crop's.
        .frame(height: InspectorSectionHeader<EmptyView>.height, alignment: .trailing)
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: phase == .idle)
        .task(id: phase) {
            switch phase {
            case .idle:
                return
            case .measuring(let lens, let source):
                guard let outcome = await model.autoDefringe(for: frame, measuredWith: lens, source: source) else {
                    phase = .idle
                    return
                }
                model.announce(outcome.text)
                phase = .finished(outcome)
            case .finished:
                try? await Task.sleep(for: AutoDefringePhase.resultDuration)
                if !Task.isCancelled { phase = .idle }
            }
        }
    }
}

/// What the file says of its lens, once: the lens it names, what the frame was taken at, and under them where Distortion's
/// curve comes from or why there is none. On a ground of its own, since it is what the tab's controls act on and not one
/// of them.
private struct LensPlate: View {
    let name: String
    /// Nil when the file gives neither a focal length nor an aperture, and the line is left out.
    let takenAt: String?
    let distortion: String

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Graphite.Metric.railItemRadius, style: .continuous)
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "camera.aperture")
                .font(.system(size: 19, weight: .ultraLight))
                .foregroundStyle(Graphite.secondaryText)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: name)
                    .font(Graphite.Typeface.label)
                    .foregroundStyle(Graphite.text)
                if let takenAt {
                    Text(verbatim: takenAt)
                        .font(Graphite.Typeface.caption)
                        .foregroundStyle(Graphite.secondaryText)
                }
                Text(verbatim: distortion)
                    .font(Graphite.Typeface.caption)
                    .foregroundStyle(Graphite.secondaryText)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.leading, 10)
        .padding(.trailing, 10)
        .padding(.vertical, 10)
        // The mock's plate: a fill a shade deeper at its top, a fine edge, and the panel's light along its top.
        .background(shape.fill(LinearGradient(colors: [Graphite.ink(0.055), Graphite.ink(0.03)], startPoint: .top, endPoint: .bottom)))
        .overlay { shape.strokeBorder(Graphite.ink(0.08), lineWidth: 1) }
        .accessibilityElement(children: .combine)
    }
}

private struct LensAmountRow: View {
    let frame: Frame
    let control: LensSettings.Control
    let offersDistortionSwitch: Bool
    @Environment(RollModel.self) private var model

    var body: some View {
        let gesture = model.lightGestureGeneration
        let slider = ManualAdjustments.Slider.lens(control)
        ManualAdjustmentRow(spec: .lensAmount(control), help: slider.adjustmentHelp,
                            value: Binding(get: { model.manualAdjustments(for: frame).value(for: slider) },
                                           set: { if model.lightGestureGeneration == gesture { model.moveLight(slider, to: $0, for: frame) } }),
                            snapshot: model.manualAdjustments(for: frame), gesture: gesture,
                            beginGesture: { model.beginLightAdjusting(for: frame) },
                            endGesture: { model.endLightAdjusting(for: frame) },
                            groupReset: { InspectorMenus.resetLens(frame, model: model) },
                            menuSwitch: offersDistortionSwitch ? { @MainActor in InspectorMenus.lensDistortion(frame, model: model) } : nil)
            .revealsEdit(.slider(slider))
    }
}

/// The hues a Defringe colour takes, as one range: a strip of the hues with two handles on it, where the tab had two sliders,
/// Low and High, a row each. The handles are those two sliders still, each a row of its own with its value, its keys, its
/// reset and its menu (`ManualAdjustmentRow`), laid one over the other on the strip (`ManualAdjustmentRowLayout`), so a
/// keyboard, VoiceOver and a typed value reach each end as they did. A press on the strip takes the nearer handle
/// (`AdjustmentSliderControl.mouseDown`), and each stops ten short of the other, as the values are kept.
private struct LensHueRow: View {
    let frame: Frame
    let title: String
    let low: LensSettings.Control
    let high: LensSettings.Control
    @Environment(RollModel.self) private var model
    @State private var isHovered = false
    @FocusState private var resetFocused: Bool

    /// What both ends' help tags and VoiceOver's hints begin with: the track is one, and the end on top answers for it
    /// wherever the pointer rests, so neither says it is the low end or the high.
    private var help: String {
        "Set the range of \(low == .purpleHueLow ? "purple" : "green") fringe hues Defringe takes. Each end stops 10 short of the other."
    }

    var body: some View {
        // What the print has, so the strip's bracket follows a handle as it is dragged.
        let settings = model.lensSettings(for: frame)
        let range = Self.range(low, in: settings)
        let isChanged = range.lowerBound != low.defaultValue || range.upperBound != high.defaultValue
        ZStack(alignment: .topLeading) {
            HStack(spacing: AdjustRowMetric.nameGap) {
                Text(verbatim: title)
                    .font(Graphite.Typeface.label)
                    .foregroundStyle(Graphite.text)
                    .lineLimit(1)
                    .fixedSize()
                    .onTapGesture(count: 2, perform: reset)
                Button(action: reset) {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 9, weight: .medium))
                        .frame(width: AdjustRowMetric.resetArrow, height: AdjustRowMetric.line)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Graphite.secondaryText)
                .focused($resetFocused)
                .disabled(!isChanged)
                .opacity(isChanged && (isHovered || resetFocused) ? 1 : 0)
                .accessibilityHidden(!isChanged)
                .help("Reset both ends of \(title.lowercased()). You can also double-click its name.")
                .accessibilityLabel("Reset \(title.lowercased())")
            }
            .frame(height: AdjustRowMetric.line)
            HueStrip(colors: low == .purpleHueLow ? HueStrip.purple : HueStrip.green,
                     low: CGFloat(range.lowerBound) / 100, high: CGFloat(range.upperBound) / 100,
                     isActive: settings.value(for: low == .purpleHueLow ? .purpleAmount : .greenAmount) > 0)
                .frame(height: AdjustRowMetric.track)
                .padding(.top, AdjustRowMetric.line)
            end(low, layout: .rangeLow, limits: 0...(range.upperBound - RollModel.lensHueGap))
            end(high, layout: .rangeHigh, limits: (range.lowerBound + RollModel.lensHueGap)...100)
        }
        .onHover { isHovered = $0 }
        .revealsEdit(.slider(.lens(low)))
    }

    private static func range(_ low: LensSettings.Control, in settings: LensSettings) -> ClosedRange<Float> {
        low == .purpleHueLow ? settings.defringe.purpleHue : settings.defringe.greenHue
    }

    private func end(_ control: LensSettings.Control, layout: ManualAdjustmentRowLayout, limits: ClosedRange<Float>) -> some View {
        let gesture = model.lightGestureGeneration
        let slider = ManualAdjustments.Slider.lens(control)
        return ManualAdjustmentRow(spec: .lensHue(control, partner: control == low ? high : low), help: help,
                                   value: Binding(get: { model.manualAdjustments(for: frame).value(for: slider) },
                                                  set: { if model.lightGestureGeneration == gesture { model.moveLight(slider, to: $0, for: frame) } }),
                                   snapshot: model.manualAdjustments(for: frame), gesture: gesture,
                                   beginGesture: { model.beginLightAdjusting(for: frame) },
                                   endGesture: { model.endLightAdjusting(for: frame) },
                                   groupReset: { InspectorMenus.resetLens(frame, model: model) },
                                   layout: layout, limits: limits)
    }

    private func reset() { model.resetLensHue(low: low, high: high, for: frame) }
}

extension RollModel {
    /// A delayed measurement must never be set on another photograph, replace a newer lens edit or join an active drag: it
    /// sets nothing then. `source` is the frame's files as they were at the press, the raw and each raw a merge was made
    /// from: a file put in the place of one since is a photograph nobody asked about (`autoStraighten`), so nothing is said
    /// of what was measured either. `onDisk` is whether each was still the file on disk when the measurement came back
    /// (`isOnDisk`); what the roll has heard of since is asked here. `suggestion` is nil when the measurement failed. One
    /// the settings already equal still says what it found, since pressing Auto again is no failure.
    func finishAutoDefringe(_ suggestion: LensSettings.Defringe?, measuredWith lens: LensSettings, source: FrameSourceRequest,
                            onDisk: Bool, for frame: Frame) -> AutoDefringeOutcome {
        guard onDisk, pictureSource(for: frame) == source else { return .photoChanged }
        guard let suggestion else { return .failed }
        guard let found = FoundFringes(suggestion) else { return .nothingFound }
        guard canAdjust(frame), manualGestures[frame.url] == nil, lensSettings(for: frame) == lens else { return .superseded }
        guard suggestion != lens.defringe else { return .found(found) }
        beginManualGesture(for: frame)
        defer { endManualGesture(for: frame, actionName: "Auto Defringe") }
        // The frame could be adjusted a moment ago, and only its raw changing on disk since can refuse the edit now.
        guard setManualAdjustments(manualAdjustments(for: frame).settingLens(lens.settingDefringe(suggestion)), for: frame) else {
            return .photoChanged
        }
        return .found(found)
    }

    /// Measures at full size, then finishes. Nil when the wait was cancelled, the roll was reset, or another frame is shown:
    /// there is nothing to say, and nowhere to say it.
    func autoDefringe(for frame: Frame, measuredWith lens: LensSettings, source: FrameSourceRequest) async -> AutoDefringeOutcome? {
        guard let films else { return nil }
        let generation = manualGeneration
        let suggestion: LensSettings.Defringe?
        do {
            suggestion = try await films.automaticDefringe(frame, settings: lens)
        } catch is CancellationError {
            return nil
        } catch {
            suggestion = nil
        }
        let onDisk = await Self.isOnDisk(source)
        guard !Task.isCancelled, generation == manualGeneration, shownFrame?.url == frame.url else { return nil }
        return finishAutoDefringe(suggestion, measuredWith: lens, source: source, onDisk: onDisk, for: frame)
    }

    /// Whether each of `source`'s files is still the one on disk. A merge has a file for each raw it was made from and a
    /// share can be slow to answer for each, so none is asked on the main actor.
    @concurrent nonisolated static func isOnDisk(_ source: FrameSourceRequest) async -> Bool { source.isCurrent }

    /// The least a Defringe hue range's two ends stand apart (`LensSettings.setting(_:to:)`).
    static let lensHueGap: Float = 10

    /// Both ends of a Defringe hue range back at their defaults, one gesture and one undo step, unless they are there: the
    /// range's name double-clicked, or the arrow beside it. Each end is kept ten from the other as it is set, so the one
    /// that has room goes first: Low, unless High stands so low that Low's default would be stopped short of it.
    func resetLensHue(low: LensSettings.Control, high: LensSettings.Control, for frame: Frame) {
        let lens = manualAdjustments(for: frame).lens
        guard lens.value(for: low) != low.defaultValue || lens.value(for: high) != high.defaultValue else { return }
        beginLightAdjusting(for: frame)
        let first = low.defaultValue <= lens.value(for: high) - Self.lensHueGap ? low : high
        for control in [first, first == low ? high : low] {
            moveLight(.lens(control), to: control.defaultValue, for: frame)
        }
        endLightAdjusting(for: frame)
    }
}

/// A Defringe range's track: the hues it can take, the part between the two handles at full strength and the rest stepped
/// back, so the range reads as a window on the strip, as the mock draws it. While its colour's Amount is 0 the range does
/// nothing, so its window rests at half strength and lights when the Amount is set. Its ends are where the handles' centres
/// travel (`AdjustmentSliderCell.barRect`).
private struct HueStrip: View {
    let colors: [Color]
    let low: CGFloat
    let high: CGFloat
    /// Its colour's Amount is above 0.
    let isActive: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let purple: [Color] = [Color(.sRGB, red: 0.24, green: 0.39, blue: 0.88), Color(.sRGB, red: 0.42, green: 0.32, blue: 0.88),
                                  Color(.sRGB, red: 0.60, green: 0.31, blue: 0.85), Color(.sRGB, red: 0.78, green: 0.27, blue: 0.75),
                                  Color(.sRGB, red: 0.88, green: 0.27, blue: 0.50)]
    static let green: [Color] = [Color(.sRGB, red: 0.78, green: 0.75, blue: 0.22), Color(.sRGB, red: 0.55, green: 0.76, blue: 0.25),
                                 Color(.sRGB, red: 0.27, green: 0.70, blue: 0.34), Color(.sRGB, red: 0.18, green: 0.68, blue: 0.55),
                                 Color(.sRGB, red: 0.18, green: 0.62, blue: 0.75)]

    private static let height: CGFloat = 5
    /// Half a knob: how far in from either end a handle's centre stands at the range's end.
    private static let inset: CGFloat = 6

    var body: some View {
        // The window is a layer of its own so that its strength can change gradually: what a Canvas draws does not animate.
        ZStack {
            Canvas { context, size in
                context.opacity = isEnabled ? 0.28 : 0.14
                fill(context, size: size)
            }
            Canvas { context, size in
                let travel = size.width - 2 * Self.inset
                let start = Self.inset + low * travel, end = Self.inset + high * travel
                context.clip(to: Path(CGRect(x: start, y: 0, width: max(0, end - start), height: size.height)))
                fill(context, size: size)
            }
            .opacity(!isEnabled ? 0.4 : isActive ? 1 : 0.5)
            .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isActive)
        }
        .accessibilityHidden(true)
    }

    private func fill(_ context: GraphicsContext, size: CGSize) {
        let strip = CGRect(x: 0, y: (size.height - Self.height) / 2, width: size.width, height: Self.height)
        context.fill(Path(roundedRect: strip, cornerRadius: Self.height / 2),
                     with: .linearGradient(Gradient(colors: colors), startPoint: CGPoint(x: strip.minX, y: 0), endPoint: CGPoint(x: strip.maxX, y: 0)))
    }
}

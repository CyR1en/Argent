import ArgentCore
import ArgentRoll
import SwiftUI

/// Common shapes share a track, like Curve's starting shapes. The menu names the current
/// ratio only when it isn't already visible here.
struct CropPresetStrip: View {
    typealias Ratio = GeometrySettings.AspectRatio
    let selected: Ratio
    let canvas: CropSizing.Size
    let select: (Ratio) -> Void
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isCompactAdjustInspector) private var compact
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered: Ratio?

    private static let presets: [Ratio] = [.free, .original, .square, .fourByFive, .sixteenByNine]

    static func height(compact: Bool) -> CGFloat { compact ? 48 : 54 }

    /// The same shortcut stays selected when X turns its frame from portrait to landscape.
    static func choices(for selection: Ratio) -> [Ratio] {
        presets.map { $0.swapped == selection ? selection : $0 }
    }

    var body: some View {
        let choices = Self.choices(for: selected)
        let track = RoundedRectangle(cornerRadius: Graphite.Metric.segmentRadius + 2, style: .continuous)
        HStack(spacing: 0) {
            ForEach(choices.indices, id: \.self) { index in
                preset(choices[index])
            }
        }
        .background {
            if let index = choices.firstIndex(of: selected) {
                GeometryReader { proxy in
                    let cell = proxy.size.width / CGFloat(choices.count)
                    let start = cell * CGFloat(index)
                    Drop(id: index, span: Span(start: start, end: start + cell)) { span in
                        // A second translucent highlight over the track washes out small
                        // text on the lighter dark themes. Use their solid field colours.
                        RoundedRectangle(cornerRadius: Graphite.Metric.segmentRadius, style: .continuous)
                            .fill(Graphite.isDark ? Graphite.control : Graphite.segmentThumb)
                            .shadow(color: .black.opacity(0.22), radius: 1.5, y: 0.5)
                            .frame(width: max(0, span.length), height: proxy.size.height)
                            .offset(x: span.start)
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .padding(2)
        .background(track.fill(Graphite.well))
        .overlay { track.strokeBorder(contrast == .increased ? Graphite.strongBorder : Graphite.hairline, lineWidth: 1) }
        .opacity(isEnabled ? 1 : 0.42)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Crop presets")
    }

    private func preset(_ ratio: Ratio) -> some View {
        let chosen = ratio == selected
        let highlighted = hovered == ratio && isEnabled
        return Button { select(ratio) } label: {
            VStack(spacing: 4) {
                CropRatioSymbol(ratio: ratio, canvas: canvas, chosen: chosen)
                    .foregroundStyle(chosen ? Graphite.selection : Graphite.secondaryText)
                Text(verbatim: ratio.inspectorTitle)
                    .font(Graphite.Typeface.caption.weight(chosen ? .medium : .regular))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .frame(height: Self.height(compact: compact) - 4)
            .foregroundStyle(chosen || highlighted ? Graphite.text : Graphite.secondaryText)
            .background {
                RoundedRectangle(cornerRadius: Graphite.Metric.segmentRadius, style: .continuous)
                    .fill(Graphite.hoverFill)
                    .opacity(highlighted && !chosen ? 1 : 0)
            }
            .contentShape(Rectangle())
            .animation(reduceMotion ? nil : Graphite.Motion.quick, value: highlighted)
            .onHover { hovered = $0 ? ratio : nil }
        }
        .buttonStyle(MaskPressStyle())
        .accessibilityLabel(ratio == .free ? "Free crop" : "\(ratio.inspectorTitle) aspect ratio")
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .help(ratio == .free ? "Resize each side freely." : ratio == .square ? "Crop to a square." :
              "Crop to \(ratio.inspectorTitle). Press X to swap orientation.")
    }
}

struct CropRatioSymbol: View {
    let ratio: GeometrySettings.AspectRatio
    let canvas: CropSizing.Size
    let chosen: Bool

    var body: some View {
        Group {
            if let aspect = ratio.ratio(canvasWidth: canvas.width, canvasHeight: canvas.height) {
                let frame = RoundedRectangle(cornerRadius: 2, style: .continuous)
                frame.fill(Graphite.ink(chosen ? 0.14 : 0))
                    .overlay { frame.strokeBorder(lineWidth: chosen ? 1.5 : 1.1) }
                    .frame(width: min(24, 17 * aspect), height: min(17, 24 / aspect))
            } else {
                Image(systemName: "crop").font(.system(size: 14, weight: chosen ? .medium : .regular))
            }
        }
        .frame(width: 24, height: 18)
        .accessibilityHidden(true)
    }
}

/// Ratio inputs and source pixel fields share a baseline and a full-field hit area.
struct CropNumberField: View {
    let axis: CropSizing.Axis
    var isRatio = false
    @Binding var text: String
    let focus: FocusState<CropSizing.Axis?>.Binding
    @State private var hovered = false
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Graphite.Metric.controlRadius, style: .continuous)
        let focused = focus.wrappedValue == axis
        let name = axis == .width ? "width" : "height"
        let title = isRatio ? "Custom ratio \(name)" : "Crop \(name) in pixels"
        HStack(spacing: Graphite.Metric.xs) {
            Text(isRatio ? name.capitalized : axis == .width ? "W" : "H")
                .font(Graphite.Typeface.small)
                .foregroundStyle(Graphite.secondaryText)
                .fixedSize()
                .accessibilityHidden(true)
            TextField(title, text: $text, prompt: Text("—"))
                .textFieldStyle(.plain)
                .multilineTextAlignment(.trailing)
                .font(Graphite.Typeface.label.monospacedDigit())
                .foregroundStyle(Graphite.text)
                .focused(focus, equals: axis)
                .accessibilityLabel(title)
            if !isRatio {
                Text("px")
                    .font(Graphite.Typeface.caption)
                    .foregroundStyle(Graphite.secondaryText)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, Graphite.Metric.s)
        .frame(maxWidth: .infinity)
        .frame(height: Graphite.Metric.controlHeight)
        .background {
            shape.fill(focused ? Graphite.control : Graphite.ink(hovered ? 0.09 : 0.05))
            shape.strokeBorder(focused ? Graphite.selection : contrast == .increased ? Graphite.strongBorder : Graphite.border,
                               lineWidth: focused ? 1.5 : 1)
        }
        // Enter through either the label or the number. AppKit selects the value on
        // keyboard focus, then its editor owns the caret and subsequent clicks.
        .overlay {
            if !focused {
                Button { focus.wrappedValue = axis } label: {
                    Color.clear.contentShape(shape)
                }
                .buttonStyle(MaskPressStyle())
                .focusable(false)
                .accessibilityHidden(true)
            }
        }
        .onHover { hovered = $0 }
        .help(isRatio ? "Use whole numbers. 16 and 9 give the same shape as 1920 and 1080."
                      : "Set the \(name) of the crop in source pixels.")
    }
}

/// Text under edit belongs to one frame and one crop. Switching photos or undoing while the
/// field has focus must never apply an old draft to a new picture.
struct CropSizeFields: View {
    let frame: Frame
    let settings: GeometrySettings
    @Environment(RollModel.self) private var model
    @Environment(\.valueEntryCommit) private var entryCommit
    @FocusState private var focus: CropSizing.Axis?
    @State private var entry: Entry?

    private struct Entry {
        let frame: URL
        let geometry: GeometrySettings
        let axis: CropSizing.Axis
        var text: String
    }

    var body: some View {
        let pixels = model.nativeCropSize(for: frame).map { CropSizing(source: $0, settings: settings).pixels }
        let locked = settings.aspectLock != .free
        HStack(spacing: Graphite.Metric.xs) {
            field(.width, pixels?.width)
            Button { model.toggleCropLock(for: frame) } label: {
                Image(systemName: locked ? "lock.fill" : "lock.open")
                    .font(.system(size: 12))
                    .frame(width: 24, height: Graphite.Metric.controlHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(InspectorQuietStyle())
            .accessibilityLabel(locked ? "Unlock aspect ratio" : "Lock aspect ratio")
            .help(locked ? "Unlock to edit width and height independently." : "Lock the current aspect ratio.")
            field(.height, pixels?.height)
        }
        .disabled(pixels == nil)
        .onChange(of: focus) { old, new in
            if new != nil { model.cropEditor.validationMessage = nil }
            if let old, old == entry?.axis { commit() }
        }
        .onChange(of: frame.url) { cancel() }
        .onChange(of: entryCommit.requests) {
            guard let draft = entry else { return }
            commit()
            if model.cropEditor.validationMessage != nil {
                entry = draft
                entryCommit.rejected?()
            }
        }
        // Tab updates the linked dimension while the next field already has focus.
        .onChange(of: settings) { if entry?.geometry != settings { entry = nil } }
        .onDisappear { commit() }
    }

    private func field(_ axis: CropSizing.Axis, _ pixels: Int?) -> some View {
        let text = Binding<String>(
            get: { entry?.axis == axis ? entry?.text ?? "" : pixels.map(String.init) ?? "—" },
            set: { value in
                guard focus == axis else { return }
                model.cropEditor.validationMessage = nil
                entry = Entry(frame: frame.url, geometry: settings, axis: axis, text: value)
            }
        )
        return CropNumberField(axis: axis, text: text, focus: $focus)
            .onSubmit { if focus == axis { focus = nil } }
            .onExitCommand {
                model.cropEditor.validationMessage = nil
                cancel()
            }
    }

    private func cancel() {
        entry = nil
        focus = nil
    }

    private func commit() {
        guard let draft = entry else { return }
        entry = nil
        guard draft.frame == frame.url, draft.frame == model.shownFrame?.url,
              draft.geometry == model.geometrySettings(for: frame) else { return }
        guard let size = Int(draft.text.trimmingCharacters(in: .whitespacesAndNewlines)), size > 0 else {
            model.cropEditor.validationMessage = "Enter a whole number of pixels."
            return
        }
        model.cropEditor.validationMessage = nil
        model.resizeCrop(draft.axis, to: size, for: frame)
    }
}

/// Place labels using the slider's nonlinear scale so a five-degree mark is really five degrees.
struct StraightenScaleLabels: View {
    private let spec = AdjustmentSliderSpec.geometry(.straighten)

    var body: some View {
        GeometryReader { proxy in
            let inset = AdjustmentSliderControl.trackInset
            let width = max(0, proxy.size.width - 2 * inset)
            ForEach([spec.range.lowerBound, -5, 0, 5, spec.range.upperBound], id: \.self) { degree in
                let sign = degree < 0 ? "−" : degree > 0 ? "+" : ""
                Text(verbatim: sign + String(Int(abs(degree))))
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(Graphite.secondaryText)
                    .fixedSize()
                    .position(x: inset + width * spec.fraction(of: degree), y: proxy.size.height / 2)
            }
        }
        .frame(height: 12)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

struct CropGridPreview: View {
    let mode: CropGridMode

    var body: some View {
        Canvas { context, size in
            let frame = CGRect(origin: .zero, size: size).insetBy(dx: 0.5, dy: 0.5)
            context.stroke(Path(roundedRect: frame, cornerRadius: 2), with: .color(Graphite.text), lineWidth: 1)
            context.stroke(mode.lines(in: frame), with: .color(Graphite.secondaryText), lineWidth: 0.7)
        }
        .frame(width: 17, height: 12)
        .padding(.trailing, 2)
    }
}

/// The four dots represent the handles on the photograph. Guided Upright connects them
/// in pairs and 4-Corner closes the shape.
struct PerspectiveToolLabel: View {
    let title: String
    let corners: Bool
    let active: Bool
    @Environment(\.isCompactAdjustInspector) private var compact

    var body: some View {
        VStack(spacing: Graphite.Metric.xs) {
            Canvas { context, size in
                let points = [CGPoint(x: 2, y: size.height - 2), CGPoint(x: 6, y: 2),
                              CGPoint(x: size.width - 6, y: 2), CGPoint(x: size.width - 2, y: size.height - 2)]
                let ink = GraphicsContext.Shading.color(active ? Graphite.selection : Graphite.text)
                var lines = Path()
                lines.addLines([points[0], points[1]])
                if corners { lines.addLine(to: points[2]) } else { lines.move(to: points[2]) }
                lines.addLine(to: points[3])
                if corners {
                    lines.closeSubpath()
                    context.fill(lines, with: .color(Graphite.ink(0.1)))
                }
                context.stroke(lines, with: ink, lineWidth: 1.3)
                for point in points {
                    context.fill(Path(ellipseIn: CGRect(x: point.x - 2, y: point.y - 2, width: 4, height: 4)), with: ink)
                }
            }
            .frame(width: 27, height: 19)
            .accessibilityHidden(true)
            Text(verbatim: title)
                .font(Graphite.Typeface.small.weight(active ? .medium : .regular))
        }
        .frame(maxWidth: .infinity, minHeight: compact ? 46 : 54)
        .contentShape(Rectangle())
    }
}

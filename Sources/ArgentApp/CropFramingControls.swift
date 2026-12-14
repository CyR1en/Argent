import ArgentCore
import ArgentRoll
import SwiftUI

/// The full list, including custom ratios, stays in the menu above these shortcuts.
struct CropPresetStrip: View {
    let selected: GeometrySettings.AspectRatio
    let canvas: CropSizing.Size
    let select: (GeometrySettings.AspectRatio) -> Void

    private static let presets: [GeometrySettings.AspectRatio] = [.free, .original, .square, .fourByFive, .sixteenByNine]

    var body: some View {
        HStack(spacing: 5) {
            ForEach(Self.presets, id: \.self) { preset in
                let ratio = selected == preset.swapped ? selected : preset
                Button { select(ratio) } label: {
                    VStack(spacing: 3) {
                        Group {
                            if let shape = ratio.ratio(canvasWidth: canvas.width, canvasHeight: canvas.height) {
                                RoundedRectangle(cornerRadius: 1.5)
                                    .strokeBorder(lineWidth: 1.2)
                                    .frame(width: min(22, 16 * shape), height: min(16, 22 / shape))
                            } else {
                                Image(systemName: "crop").font(.system(size: 13))
                            }
                        }
                        .frame(height: 19)
                        .accessibilityHidden(true)
                        Text(verbatim: ratio.inspectorTitle)
                            .font(Graphite.Typeface.caption)
                            .lineLimit(1)
                            .minimumScaleFactor(0.86)
                    }
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PresetStyle(selected: ratio == selected))
                .accessibilityLabel(ratio == .free ? "Free crop" : "\(ratio.inspectorTitle) aspect ratio")
                .accessibilityAddTraits(ratio == selected ? .isSelected : [])
                .help(ratio == .free ? "Resize each side freely." : "Crop to \(ratio.inspectorTitle). Press X to swap orientation.")
            }
        }
    }

    private struct PresetStyle: ButtonStyle {
        let selected: Bool
        @State private var hovered = false
        @Environment(\.colorSchemeContrast) private var contrast

        func makeBody(configuration: Configuration) -> some View {
            let shape = RoundedRectangle(cornerRadius: Graphite.Metric.controlRadius, style: .continuous)
            configuration.label
                .foregroundStyle(selected ? Graphite.selection : hovered ? Graphite.text : Graphite.secondaryText)
                .background {
                    shape.fill(selected ? Graphite.selection.opacity(0.11) : Graphite.ink(hovered ? 0.1 : 0.045))
                    shape.strokeBorder(selected ? Graphite.selection.opacity(0.65) : Graphite.hairline,
                                       lineWidth: contrast == .increased || (selected && hovered) ? 1.5 : 1)
                }
                .opacity(configuration.isPressed ? 0.7 : 1)
                .onHover { hovered = $0 }
        }
    }
}

/// Text under edit belongs to one frame and one crop. Switching photos or undoing while the
/// field has focus must never apply an old draft to a new picture.
struct CropSizeFields: View {
    let frame: Frame
    let settings: GeometrySettings
    @Environment(RollModel.self) private var model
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
        HStack(spacing: 3) {
            field(.width, pixels?.width)
            Button { model.toggleCropLock(for: frame) } label: {
                Image(systemName: locked ? "lock.fill" : "lock.open")
                    .font(.system(size: 11))
                    .frame(width: 22, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(InspectorQuietStyle())
            .accessibilityLabel(locked ? "Unlock aspect ratio" : "Lock aspect ratio")
            .help(locked ? "Unlock to edit width and height independently." : "Lock the current aspect ratio.")
            field(.height, pixels?.height)
            Text("px")
                .font(Graphite.Typeface.small)
                .foregroundStyle(Graphite.secondaryText)
                .padding(.leading, 4)
                .accessibilityHidden(true)
        }
        .disabled(pixels == nil)
        .onChange(of: focus) { old, new in
            if new != nil { model.cropEditor.validationMessage = nil }
            if let old, old == entry?.axis { commit() }
        }
        .onChange(of: frame.url) { cancel() }
        // Tab updates the linked dimension while the next field already has focus.
        .onChange(of: settings) { if entry?.geometry != settings { entry = nil } }
        .onDisappear { commit() }
    }

    private func field(_ axis: CropSizing.Axis, _ pixels: Int?) -> some View {
        let title = axis == .width ? "Crop width" : "Crop height"
        let text = Binding<String>(
            get: { entry?.axis == axis ? entry?.text ?? "" : pixels.map(String.init) ?? "—" },
            set: { value in
                guard focus == axis else { return }
                entry = Entry(frame: frame.url, geometry: settings, axis: axis, text: value)
            }
        )
        let shape = RoundedRectangle(cornerRadius: Graphite.Metric.controlRadius, style: .continuous)
        return HStack(spacing: 3) {
            Text(axis == .width ? "W" : "H")
                .font(Graphite.Typeface.small)
                .foregroundStyle(Graphite.secondaryText)
                .accessibilityHidden(true)
            TextField(title, text: text)
                .textFieldStyle(.plain)
                .multilineTextAlignment(.trailing)
                .font(Graphite.Typeface.label.monospacedDigit())
                .foregroundStyle(Graphite.text)
                .focused($focus, equals: axis)
                .onSubmit { if focus == axis { focus = nil } }
                .onExitCommand(perform: cancel)
                .accessibilityLabel("\(title) in pixels")
        }
        .padding(.horizontal, 9)
        .frame(height: 28)
        .background {
            shape.fill(Graphite.ink(0.055))
            shape.strokeBorder(focus == axis ? Graphite.selection : Graphite.hairline, lineWidth: 1)
        }
        .help("Set the \(axis == .width ? "width" : "height") of the crop in source pixels.")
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
        model.resizeCrop(draft.axis, to: size, for: frame)
    }
}

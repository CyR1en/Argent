import ArgentCore
import ArgentRoll
import SwiftUI

// MARK: - Output choices

/// The output choices in the Develop page's panel (`DevelopPanel`), bound to the settings kept for every
/// roll (`RollModel.output`).
@MainActor enum OutputPicker {
    static func format(_ output: Binding<OutputSettings>) -> some View {
        OutputMenu(title: "Format", selection: output.format, options: OutputSettings.Format.allCases, name: \.title,
                   help: "The developed files' format: JPEG and HEIC at the quality chosen, or uncompressed 16-bit TIFF")
    }

    static func space(_ output: Binding<OutputSettings>) -> some View {
        OutputMenu(title: "Color space", selection: output.space, options: OutputSpace.allCases, name: \.title,
                   help: "The color space the developed files are written in, its profile embedded. Previews show the film in it too")
    }

    static func size(_ output: Binding<OutputSettings>, frame: Frame?) -> some View {
        OutputSizeControl(size: output.size, frame: frame)
    }

    /// Grain: its two choices side by side, the stock panel's and the Roll menu's own.
    static func grain(_ output: Binding<OutputSettings>) -> some View {
        GraphiteSegmented(selection: output.grain,
                          segments: OutputSettings.Grain.allCases.map { .init(value: $0, title: $0.title, help: grainHelp) },
                          size: .regular, fillsWidth: true)
            .accessibilityLabel("Grain")
    }

    static let grainHelp = "Natural develops the stock's film grain into the files; Off leaves it out"
}

extension OutputSettings.Size {
    /// Use exactly the encoder's rounding, including its no-upscale rule.
    func applied(to crop: ARWLayout.Size) -> ARWLayout.Size {
        let longest = max(crop.width, crop.height)
        guard let longEdge, longEdge < longest else { return crop }
        let resized = AreaResize.size(width: crop.width, height: crop.height, scale: Double(longEdge) / Double(longest))
        return .init(width: resized.width, height: resized.height)
    }
}

/// A custom size takes effect only on Apply. The edit is separate from the crop and only
/// limits the longest side of the finished picture, so small photos are never enlarged.
private struct OutputSizeControl: View {
    typealias Size = OutputSettings.Size
    @Binding var size: Size
    let frame: Frame?
    @Environment(RollModel.self) private var model
    @State private var measured: FrameNativeSize?
    @State private var draft = ""
    @State private var editing = false
    @FocusState private var focused: Bool

    private var croppedPixels: ARWLayout.Size? {
        guard let frame, let source = model.nativeCropSize(for: frame)
            ?? measured?.orientedSize(for: model.pictureSource(for: frame), portrait: frame.info.isPortrait) else { return nil }
        return CropSizing(source: source, settings: model.geometrySettings(for: frame)).pixels
    }

    private var choice: Binding<Size?> {
        Binding(get: { size }, set: { value in
            if let value {
                size = value
            } else {
                draft = String(size.longEdge ?? 2048)
                editing = true
            }
        })
    }

    private var limit: Size.LongEdge? {
        Int(draft.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap(Size.LongEdge.init)
    }

    var body: some View {
        let sizes = Size.pickerOptions + (size.isCustom ? [size] : [])
        OutputMenu(title: "Size", selection: choice, options: sizes.map(Optional.some) + [nil],
                   name: { $0?.title ?? "Custom…" },
                   help: "Limit the long edge after cropping. Smaller photos keep their native size.",
                   dividerBefore: .some(nil))
            .popover(isPresented: $editing, arrowEdge: .leading) {
                VStack(alignment: .leading, spacing: Graphite.Metric.m) {
                    Text("Resize on export")
                        .font(Graphite.Typeface.label.weight(.semibold))
                    HStack {
                        Text("Long edge").font(Graphite.Typeface.label)
                        Spacer()
                        TextField("Long edge in pixels", text: $draft)
                            .focused($focused)
                            .textFieldStyle(.roundedBorder)
                            .multilineTextAlignment(.trailing)
                            .monospacedDigit()
                            .frame(width: 82)
                            .onSubmit(apply)
                            .accessibilityLabel("Long edge in pixels")
                        Text("px").foregroundStyle(Graphite.secondaryText)
                    }
                    Group {
                        if let limit, let source = croppedPixels {
                            let resized = Size.custom(limit).applied(to: source)
                            if resized == source {
                                Text("Native size · \(source.width) × \(source.height) px")
                                    .monospacedDigit()
                            } else {
                                Text("Export · \(resized.width) × \(resized.height) px")
                                    .monospacedDigit()
                            }
                        } else if limit != nil {
                            Text("Keeps the crop’s aspect ratio. Smaller photos stay at their original size.")
                        } else {
                            Text("Enter a whole number from 1 to 16,384.")
                        }
                    }
                    .font(Graphite.Typeface.small)
                    .foregroundStyle(limit == nil ? Graphite.text : Graphite.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Spacer()
                        Button("Cancel") { editing = false }
                            .buttonStyle(.graphite(.secondary, size: .small))
                            .keyboardShortcut(.cancelAction)
                        Button("Apply", action: apply)
                            .buttonStyle(.graphite(.primary, size: .small))
                            .disabled(limit == nil)
                    }
                }
                .foregroundStyle(Graphite.text)
                .frame(width: 228)
                .padding(16)
                .onAppear { focused = true }
                .task(id: frame.map { model.pictureSource(for: $0) }) {
                    guard let frame, model.nativeCropSize(for: frame) == nil else { return }
                    measured = await FrameNativeSize.load(model.pictureSource(for: frame))
                }
            }
    }

    private func apply() {
        guard let limit else { return }
        size = .custom(limit)
        editing = false
    }
}

/// A pop-up of one output choice: the value on a matte face as wide as offered, its choices with
/// the current one checked.
struct OutputMenu<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let options: [Value]
    let name: (Value) -> String
    let help: String
    /// A choice set apart from the ones before it by a rule: one that asks for something more, as Custom… does.
    var dividerBefore: Value?

    var body: some View {
        Menu {
            Picker(title, selection: $selection) {
                ForEach(options, id: \.self) { option in
                    if option == dividerBefore { Divider() }
                    Text(name(option)).tag(option)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            MenuFace(text: name(selection), minWidth: 96)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        // A menu drawn by its own label loses its accessibility label (macOS 27), so VoiceOver
        // gets the system's pop-up for the same choice: its name, its value and its choices.
        .accessibilityRepresentation {
            Picker(title, selection: $selection) {
                ForEach(options, id: \.self) { Text(name($0)).tag($0) }
            }
            .pickerStyle(.menu)
            // A picker standing in for a menu drops its title as its label unless given it again.
            .accessibilityLabel(title)
        }
        .help(help)
        .frame(maxWidth: .infinity)
    }
}

/// JPEG and HEIC quality, 0 to 100 as Lightroom's: its number, which can be typed, and a slider, in one
/// field. Dimmed for the uncompressed TIFF, whose number reads "–".
struct QualityControl: View {
    @Binding var output: OutputSettings
    /// Dimmed with the panel's other choices while they wait for a develop to end.
    @Environment(\.isEnabled) private var isEnabled
    /// The number being typed in. The page opens with nothing typed in: AppKit would give the
    /// field its first focus and select "92" in the system's highlight, the only colour on the
    /// page, where the keyboard belongs to the grid.
    @FocusState private var isTyping: Bool

    var body: some View {
        SliderField(valueWidth: 42) {
            number
        } slider: {
            slider
        }
        .disabled(!output.format.hasQuality)
        .opacity(output.format.hasQuality && isEnabled ? 1 : 0.42)
    }

    private var quality: Binding<Double> {
        Binding(get: { Double(output.quality) }, set: { value in
            let rounded = Int(value.rounded())
            if rounded != output.quality { output.quality = rounded }
        })
    }

    private var typed: Binding<Int> {
        let range = OutputSettings.qualityRange
        return Binding(get: { output.quality }, set: { value in
            let clamped = min(max(value, range.lowerBound), range.upperBound)
            if clamped != output.quality { output.quality = clamped }
        })
    }

    // No step, which would draw a tick for each of the 101 values; the binding rounds instead.
    // No help tag either: on macOS 27 a slider's help, or its accessibility hint, becomes its
    // accessibility role description, so VoiceOver read the tag where it says "slider". The tag
    // is the number's.
    private var slider: some View {
        let range = OutputSettings.qualityRange
        return Slider(value: quality, in: Double(range.lowerBound)...Double(range.upperBound))
            .controlSize(.small)
            .tint(Graphite.text)
            .accessibilityLabel("Quality")
            .accessibilityValue(output.format.hasQuality ? "\(output.quality)" : "None, TIFF is uncompressed")
    }

    @ViewBuilder private var number: some View {
        Group {
            if output.format.hasQuality {
                TextField("Quality", value: typed, format: IntegerFormatStyle<Int>().grouping(.never))
                    .textFieldStyle(.plain)
                    .multilineTextAlignment(.center)
                    .focused($isTyping)
                    .task {
                        // After the window has made the field its first responder.
                        await Task.yield()
                        isTyping = false
                    }
                    .accessibilityLabel("Quality number")
            } else {
                Text(verbatim: "–").accessibilityHidden(true)
            }
        }
        .font(Graphite.Typeface.number)
        .foregroundStyle(Graphite.text)
        .help(output.format.hasQuality ? "Higher keeps more detail in larger files; 92 is Argent's default. Type a number from 0 to 100."
                                       : "TIFF is uncompressed and has no quality")
    }
}

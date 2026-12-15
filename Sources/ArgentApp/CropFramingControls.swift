import ArgentCore
import ArgentRoll
import SwiftUI

/// Every shape Crop offers, a glyph over its name each, as the panel's spine has its focuses: the chosen one sits on a
/// soft lens, with no track round the set. The ratios stand the way the crop does, upright or on its side, so a tile
/// always shows the frame a click gives, and the pair beside the heading turns them all (`CropOrientationPair`).
struct CropAspectTiles: View {
    typealias Ratio = GeometrySettings.AspectRatio
    let selected: Ratio
    let canvas: CropSizing.Size
    let isPortrait: Bool
    let select: (Ratio) -> Void
    let custom: () -> Void
    @Environment(\.isCompactAdjustInspector) private var compact
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let columns = 5
    static let spacing: CGFloat = 2

    static func tileHeight(compact: Bool) -> CGFloat { compact ? 38 : 42 }

    /// Both rows and the room between them: what the custom ratio's fields take in their place.
    static func height(compact: Bool) -> CGFloat { 2 * tileHeight(compact: compact) + spacing }

    /// `ratio` upright or on its side. Original, Free and a square have one way to stand.
    static func oriented(_ ratio: Ratio, portrait: Bool) -> Ratio {
        guard case .custom(let width, let height) = ratio else { return ratio }
        return .custom(width: portrait ? min(width, height) : max(width, height),
                       height: portrait ? max(width, height) : min(width, height))
    }

    /// The nine shapes in the order the tiles show them; the tenth tile is a ratio of one's own.
    static func choices(portrait: Bool) -> [Ratio] {
        [.original, .free] + Ratio.presets.map { oriented($0, portrait: portrait) }
    }

    /// Whether `ratio` is none of the nine, either way up: its tile is Custom's.
    static func isCustom(_ ratio: Ratio) -> Bool {
        !choices(portrait: true).contains(oriented(ratio, portrait: true))
    }

    var body: some View {
        let choices = Self.choices(portrait: isPortrait)
        VStack(spacing: Self.spacing) {
            ForEach(0..<2, id: \.self) { row in
                HStack(spacing: Self.spacing) {
                    ForEach(0..<Self.columns, id: \.self) { column in
                        let index = row * Self.columns + column
                        if index < choices.count { tile(choices[index]) } else { customTile }
                    }
                }
            }
        }
        .opacity(isEnabled ? 1 : 0.42)
        .animation(reduceMotion ? nil : Graphite.Motion.swell, value: isPortrait)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Aspect ratio")
    }

    private func tile(_ ratio: Ratio) -> some View {
        let chosen = ratio == selected
        return Button { select(ratio) } label: {
            CropTileFace(title: ratio.inspectorTitle, chosen: chosen) {
                CropRatioSymbol(ratio: ratio, canvas: canvas, chosen: chosen, isPortrait: isPortrait)
            }
        }
        .buttonStyle(CropTileStyle(chosen: chosen, height: Self.tileHeight(compact: compact)))
        .accessibilityLabel(ratio == .free ? "Free crop" : ratio == .original ? "Original aspect ratio" : "\(ratio.inspectorTitle) aspect ratio")
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .help(ratio == .free ? "Resize each side freely." : ratio == .original ? "Keep the photo’s own shape."
              : ratio == .square ? "Crop to a square." : "Crop to \(ratio.inspectorTitle). Press X to turn it.")
    }

    /// A ratio of one's own: the tile says it while it is the crop's, where its name fits.
    private var customTile: some View {
        let chosen = Self.isCustom(selected)
        let title = chosen && selected.inspectorTitle.count <= 5 ? selected.inspectorTitle : "Custom"
        return Button(action: custom) {
            CropTileFace(title: title, chosen: chosen) {
                if chosen {
                    CropRatioSymbol(ratio: selected, canvas: canvas, chosen: true)
                } else {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .regular))
                        .frame(width: CropRatioSymbol.box.width, height: CropRatioSymbol.box.height)
                        .accessibilityHidden(true)
                }
            }
        }
        .buttonStyle(CropTileStyle(chosen: chosen, height: Self.tileHeight(compact: compact)))
        .accessibilityLabel(chosen ? "Custom aspect ratio, \(selected.inspectorTitle)" : "Custom aspect ratio")
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .help("Enter a ratio of your own, such as 21:9.")
    }
}

/// A tile's glyph over its name.
private struct CropTileFace<Glyph: View>: View {
    let title: String
    let chosen: Bool
    @ViewBuilder var glyph: Glyph

    var body: some View {
        VStack(spacing: 4) {
            glyph
            Text(verbatim: title)
                .font(Graphite.Typeface.caption.weight(chosen ? .medium : .regular))
                .lineLimit(1)
                // A name a point wider than its tile runs into the room beside it, where a cut one would read as broken.
                .fixedSize()
        }
        .frame(maxWidth: .infinity)
    }
}

/// A tile on the panel: secondary at rest, the text's colour on a light fill under the pointer, and on the lens with its
/// glyph in the selection colour while it is the choice (`ThemeTests.cropTilesStayReadableInEveryPalette`).
struct CropTileStyle: ButtonStyle {
    var chosen: Bool
    var height: CGFloat
    /// As wide as it is given, a tile; or this wide, a glyph's button.
    var width: CGFloat?
    var radius: CGFloat = Graphite.Metric.controlRadius

    static let chosenInk = 0.11
    static let hoverInk = 0.06

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, chosen: chosen, height: height, width: width, radius: radius)
    }

    private struct Face: View {
        let configuration: ButtonStyle.Configuration
        let chosen: Bool
        let height: CGFloat
        let width: CGFloat?
        let radius: CGFloat
        @State private var isHovered = false
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.colorSchemeContrast) private var contrast
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            let lit = isHovered && isEnabled
            configuration.label
                .foregroundStyle(chosen || lit ? Graphite.text : Graphite.secondaryText)
                .frame(maxWidth: width == nil ? .infinity : nil)
                .frame(width: width, height: height)
                .background {
                    if chosen {
                        // The lens: lighter than the panel in either appearance, as a segmented track's thumb is, so the
                        // selection colour keeps its contrast on it in the light themes whose own is pale.
                        shape.fill(Graphite.isDark ? AnyShapeStyle(Graphite.ink(CropTileStyle.chosenInk)) : AnyShapeStyle(Graphite.segmentThumb))
                            .shadow(color: .black.opacity(Graphite.isDark ? 0 : 0.14), radius: 1, y: 0.5)
                    } else {
                        shape.fill(Graphite.ink(configuration.isPressed ? 0.1 : lit ? CropTileStyle.hoverInk : 0))
                    }
                }
                .overlay { if chosen, contrast == .increased { shape.strokeBorder(Graphite.strongBorder, lineWidth: 1) } }
                .contentShape(shape)
                .onHover { isHovered = $0 }
                .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isHovered)
                .animation(reduceMotion ? nil : Graphite.Motion.quick, value: chosen)
                .pressSpring(configuration.isPressed, depth: 0.96)
        }
    }
}

/// A shape drawn to its own proportions. Free, which has none, is a broken line, standing the way the crop does.
struct CropRatioSymbol: View {
    let ratio: GeometrySettings.AspectRatio
    let canvas: CropSizing.Size
    let chosen: Bool
    var isPortrait = false

    static let box = CGSize(width: 22, height: 16)

    var body: some View {
        let free = ratio == .free
        let aspect = ratio.ratio(canvasWidth: canvas.width, canvasHeight: canvas.height) ?? (isPortrait ? 0.75 : 4.0 / 3)
        let frame = RoundedRectangle(cornerRadius: 2, style: .continuous)
        frame.fill(Graphite.ink(chosen && !free ? 0.12 : 0))
            .overlay {
                frame.strokeBorder(style: StrokeStyle(lineWidth: chosen ? 1.4 : 1.1, dash: free ? [2.6, 2.2] : []))
                    .foregroundStyle(chosen ? AnyShapeStyle(Graphite.selection) : AnyShapeStyle(.foreground))
            }
            .frame(width: min(Self.box.width, Self.box.height * aspect), height: min(Self.box.height, Self.box.width / aspect))
            .frame(width: Self.box.width, height: Self.box.height)
            .accessibilityHidden(true)
    }
}

/// Which way the crop stands, beside Aspect's heading: the one it has is on the lens, and the other turns it (`X`).
/// A square has neither.
struct CropOrientationPair: View {
    let isPortrait: Bool
    let turn: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: 2) {
            way(portrait: false)
            way(portrait: true)
        }
        .opacity(isEnabled ? 1 : 0.42)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Crop orientation")
    }

    private func way(portrait: Bool) -> some View {
        let chosen = portrait == isPortrait && isEnabled
        let frame = RoundedRectangle(cornerRadius: 1.5, style: .continuous)
        return Button { if !chosen { turn() } } label: {
            frame.strokeBorder(lineWidth: chosen ? 1.4 : 1.1)
                .foregroundStyle(chosen ? AnyShapeStyle(Graphite.selection) : AnyShapeStyle(.foreground))
                .frame(width: portrait ? 9 : 13, height: portrait ? 13 : 9)
        }
        .buttonStyle(CropTileStyle(chosen: chosen, height: 20, width: 26, radius: 5))
        .accessibilityLabel(portrait ? "Portrait" : "Landscape")
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .help(chosen ? (portrait ? "The crop is upright." : "The crop is on its side.")
              : (portrait ? "Turn the crop upright (X)" : "Turn the crop on its side (X)"))
    }
}

/// A number typed into Crop's page. A custom ratio's two sides are fields on a fill, which wait to be filled in; the
/// crop's size in pixels is a value, plain until the pointer is over it or the keyboard is in it, as a slider's is.
struct CropNumberField: View {
    let axis: CropSizing.Axis
    var isRatio = false
    @Binding var text: String
    let focus: FocusState<CropSizing.Axis?>.Binding
    @State private var hovered = false
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var isEnabled

    /// What a size's figures take in the row's digits, which are all one width: four at the least, so an empty field
    /// is still a field, and one more than it holds while it is typed in, for the caret.
    static func width(of text: String) -> CGFloat {
        let digit = ("0" as NSString).size(withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)]).width
        return (CGFloat(max(4, min(text.count, 7))) * digit + 3).rounded(.up)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: isRatio ? Graphite.Metric.controlRadius : 5, style: .continuous)
        let focused = focus.wrappedValue == axis
        let name = axis == .width ? "width" : "height"
        let title = isRatio ? "Custom ratio \(name)" : "Crop \(name) in pixels"
        HStack(spacing: Graphite.Metric.xs) {
            if isRatio {
                Text(name.capitalized)
                    .font(Graphite.Typeface.small)
                    .foregroundStyle(Graphite.secondaryText)
                    .fixedSize()
                    .accessibilityHidden(true)
            }
            TextField(title, text: $text, prompt: Text("—"))
                .textFieldStyle(.plain)
                // A size's two fields stand close either side of their "×".
                .multilineTextAlignment(isRatio || axis == .width ? .trailing : .leading)
                .font(isRatio ? Graphite.Typeface.label.monospacedDigit() : Graphite.Typeface.number)
                .foregroundStyle(isEnabled ? Graphite.text : Graphite.tertiaryText)
                .focused(focus, equals: axis)
                .accessibilityLabel(title)
                // A size is as wide as its figures; a ratio's side fills its field.
                .frame(width: isRatio ? nil : Self.width(of: text))
        }
        .padding(.horizontal, isRatio ? Graphite.Metric.s : 4)
        .frame(maxWidth: isRatio ? .infinity : nil)
        .frame(height: isRatio ? Graphite.Metric.controlHeight : 22)
        .background {
            if isRatio {
                shape.fill(focused ? Graphite.control : Graphite.ink(hovered ? 0.09 : 0.05))
                shape.strokeBorder(focused ? Graphite.selection : contrast == .increased ? Graphite.strongBorder : Graphite.border,
                                   lineWidth: focused ? 1.5 : 1)
            } else {
                shape.fill(focused ? Graphite.control : hovered && isEnabled ? Graphite.hoverFill : .clear)
            }
        }
        // Enter through anywhere on the field. AppKit selects the value on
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
        /// The picture the figures were typed against: a raw put in its place has other pixels to count.
        let source: FrameSourceRequest
        let geometry: GeometrySettings
        let axis: CropSizing.Axis
        var text: String
    }

    var body: some View {
        let pixels = model.nativeCropSize(for: frame).map { CropSizing(source: $0, settings: settings).pixels }
        let locked = settings.aspectLock != .free
        HStack(spacing: 0) {
            Text("Size")
                .font(Graphite.Typeface.label)
                .foregroundStyle(Graphite.text)
                .accessibilityHidden(true)
            Spacer(minLength: Graphite.Metric.s)
            field(.width, pixels?.width)
            Text(verbatim: "×")
                .font(Graphite.Typeface.small)
                .foregroundStyle(Graphite.tertiaryText)
                .accessibilityHidden(true)
            field(.height, pixels?.height)
            Text("px")
                .font(Graphite.Typeface.caption)
                .foregroundStyle(Graphite.secondaryText)
                .padding(.leading, 1)
                .accessibilityHidden(true)
            Button { model.toggleCropLock(for: frame) } label: {
                Image(systemName: locked ? "lock.fill" : "lock.open")
                    .font(.system(size: 11))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(InspectorQuietStyle())
            .padding(.leading, 6)
            // The lock's own box ends where the column does, its glyph a little inside it.
            .padding(.trailing, -4)
            .accessibilityLabel(locked ? "Unlock aspect ratio" : "Lock aspect ratio")
            .help(locked ? "The sides keep their ratio. Unlock to set width and height independently." : "Lock the crop’s current shape.")
        }
        .frame(height: 22)
        .disabled(pixels == nil)
        .onChange(of: focus) { old, new in
            if new != nil { model.cropEditor.validationMessage = nil }
            if let old, old == entry?.axis { commit() }
        }
        // Another raw at the path: what was typed, and anything said about it, was about the one before.
        .onChange(of: model.pictureSource(for: frame)) {
            cancel()
            model.cropEditor.validationMessage = nil
        }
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
                entry = Entry(source: model.pictureSource(for: frame), geometry: settings, axis: axis, text: value)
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
        guard draft.source == model.pictureSource(for: frame), draft.source.frame == model.shownFrame?.url,
              draft.geometry == model.geometrySettings(for: frame) else { return }
        guard let size = Int(draft.text.trimmingCharacters(in: .whitespacesAndNewlines)), size > 0 else {
            model.cropEditor.validationMessage = "Enter a whole number of pixels."
            return
        }
        model.cropEditor.validationMessage = nil
        model.resizeCrop(draft.axis, to: size, for: frame)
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
    }
}

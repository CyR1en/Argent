import ArgentCore
import ArgentRoll
import SwiftUI

/// The Adjust inspector's Crop page, in two faces behind one switch (`CropFace`). Crop is the frame's shape: its aspect and
/// Constrain to Image, the quarter turns and flips, and Straighten with Level. Perspective is what is under the crop: Guided
/// Upright and 4-Corner, then the Transform sliders in their pairs. Until 2026-12-07 the second was two groups folded under
/// the first. The crop's own handles are on the photograph under either face.
struct CropTransformView: View {
    let frame: Frame
    @Environment(RollModel.self) private var model
    @State private var isEditingAspect = false
    @State private var aspectWidth = ""
    @State private var aspectHeight = ""
    @FocusState private var aspectField: AspectField?

    private enum AspectField: Hashable { case width, height }

    private static let aspectRatios: [GeometrySettings.AspectRatio] = [.original, .free] + GeometrySettings.AspectRatio.presets
    private static let perspectiveControls: [GeometrySettings.Control] = [.vertical, .horizontal, .aspect, .scale, .offsetX, .offsetY]

    var body: some View {
        let settings = model.geometrySettings(for: frame)
        VStack(alignment: .leading, spacing: AdjustRowMetric.sectionSpacing) {
            GraphiteSegmented(selection: Binding(get: { model.cropFace }, set: { model.cropFace = $0 }), segments: [
                .init(value: CropFace.crop, title: "Crop", help: "The frame's shape: aspect, rotation, flips and Straighten."),
                .init(value: CropFace.perspective, title: "Perspective", help: "Guided Upright, 4-Corner and the Transform sliders."),
            ], fillsWidth: true)
            .accessibilityLabel("Crop or Perspective")
            switch model.cropFace {
            case .crop:
                cropSection(settings)
                rotationSection
            case .perspective:
                warpSection(settings)
                transformSection(settings)
            }
        }
        .disabled(!model.canAdjust(frame))
        // A tool taken in hand elsewhere, by a key or the photograph's menu, brings the face that has its button.
        .onChange(of: model.cropEditor.activeTool, initial: true) { _, tool in
            if let face = tool.face, face != model.cropFace { model.cropFace = face }
        }
    }

    private func cropSection(_ settings: GeometrySettings) -> some View {
        VStack(alignment: .leading, spacing: AdjustRowMetric.rowSpacing) {
            InspectorSectionHeader(title: "Aspect") {
                Menu {
                    ForEach(Self.aspectRatios, id: \.self) { ratio in
                        Button {
                            isEditingAspect = false
                            model.setCropAspectLock(ratio, for: frame)
                        } label: {
                            if ratio == settings.aspectLock {
                                Label(ratio.inspectorTitle, systemImage: "checkmark")
                            } else {
                                Text(verbatim: ratio.inspectorTitle)
                            }
                        }
                    }
                    Divider()
                    Button("Custom…") { editAspect(settings.aspectLock) }
                } label: {
                    InspectorChipFace(text: settings.aspectLock.inspectorTitle)
                }
                .graphiteMenu()
                .accessibilityLabel("Crop aspect ratio")
                .accessibilityValue(settings.aspectLock.inspectorTitle)
                iconButton("rectangle.portrait.rotate", help: "Swap crop orientation (X)") {
                    model.swapCropOrientation(for: frame)
                }
            }
            .revealsEdit(.crop)
            if isEditingAspect { customAspectBar }
            HStack {
                Text("Constrain to Image")
                    .font(Graphite.Typeface.label)
                    .foregroundStyle(Graphite.text)
                    .accessibilityHidden(true)
                Spacer(minLength: 0)
                InspectorSwitch(title: "Constrain to Image", isOn: settings.constrainToImage,
                                help: "Keep the crop inside the image bounds when rotating or correcting perspective.") {
                    model.setConstrainToImage(!model.geometrySettings(for: frame).constrainToImage, for: frame)
                }
            }
            .revealsEdit(.constrainToImage)
        }
    }

    private var customAspectBar: some View {
        HStack(spacing: Graphite.Metric.s) {
            aspectInput("Crop width", prompt: "W", value: $aspectWidth, field: .width)
            Text(":")
                .font(Graphite.Typeface.small)
                .foregroundStyle(Graphite.secondaryText)
                .accessibilityHidden(true)
            aspectInput("Crop height", prompt: "H", value: $aspectHeight, field: .height)
            Spacer(minLength: 0)
            quietButton("Apply", action: applyCustomAspect)
                .disabled(customAspect == nil)
            quietButton("Cancel") { isEditingAspect = false }
        }
        .onSubmit(applyCustomAspect)
        .onExitCommand { isEditingAspect = false }
    }

    private func aspectInput(_ title: String, prompt: String, value: Binding<String>, field: AspectField) -> some View {
        TextField(title, text: value, prompt: Text(verbatim: prompt))
            .modifier(AdjustValueFieldStyle(isFocused: aspectField == field, isHovered: true, isZero: false, width: 36, height: 22))
            .focused($aspectField, equals: field)
            .help("Enter a whole number from 1 to 999.")
    }

    private var customAspect: GeometrySettings.AspectRatio? {
        guard let width = Int(aspectWidth), let height = Int(aspectHeight),
              (1...999).contains(width), (1...999).contains(height) else { return nil }
        return .custom(width: width, height: height)
    }

    private func editAspect(_ current: GeometrySettings.AspectRatio) {
        if case .custom(let width, let height) = current {
            aspectWidth = String(width)
            aspectHeight = String(height)
        } else {
            aspectWidth = ""
            aspectHeight = ""
        }
        isEditingAspect = true
        aspectField = .width
    }

    private func applyCustomAspect() {
        guard let customAspect else { return }
        model.setCropAspectLock(customAspect, for: frame)
        isEditingAspect = false
    }

    private var rotationSection: some View {
        VStack(alignment: .leading, spacing: AdjustRowMetric.rowSpacing) {
            InspectorSectionHeader(title: "Rotate & Flip")
            HStack(spacing: 0) {
                // The mock's four: a quarter turn each way as an open arrow round, and each flip as a pair of mirrored
                // triangles across a dashed axis, a figure SF Symbols does not have without arrows over it.
                iconButton("arrow.counterclockwise", help: "Rotate 90° left (⌘[)", expands: true) {
                    model.rotateCropCounterClockwise(for: frame)
                }
                iconButton("arrow.clockwise", help: "Rotate 90° right (⌘])", expands: true) {
                    model.rotateCropClockwise(for: frame)
                }
                iconButton(help: "Flip horizontally", expands: true) {
                    model.flipCropHorizontal(for: frame)
                } label: {
                    FlipGlyph(axis: .vertical)
                }
                iconButton(help: "Flip vertically", expands: true) {
                    model.flipCropVertical(for: frame)
                } label: {
                    FlipGlyph(axis: .horizontal)
                }
            }
            // The four in one track, as a segmented control's, with a fine edge (the mock's Rotate & Flip).
            .padding(2)
            .background(Graphite.ink(0.055), in: RoundedRectangle(cornerRadius: Graphite.Metric.actionRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Graphite.Metric.actionRadius, style: .continuous)
                    .strokeBorder(Graphite.hairline, lineWidth: 1)
            }
            .revealsEdit(.orientation)
            HStack(alignment: .bottom, spacing: Graphite.Metric.m) {
                GeometryAdjustmentRow(frame: frame, control: .straighten)
                toolButton(isActive: model.cropEditor.activeTool == .level, action: { toggleTool(.level) }) {
                    HStack(spacing: 5) {
                        Image(systemName: "level")
                            .font(.system(size: 11, weight: .light))
                            .accessibilityHidden(true)
                        Text("Level")
                    }
                    .fixedSize()
                }
                .padding(.bottom, 2)
                .help("Drag along a horizon or vertical edge on the photograph to level it.")
            }
            .padding(.top, AdjustRowMetric.rowSpacing)
        }
    }

    /// The Transform sliders, in the pairs they are read in: the two tilts, Aspect with Scale, and the two offsets.
    private func transformSection(_ settings: GeometrySettings) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(Self.perspectiveControls.enumerated()), id: \.element) { index, control in
                GeometryAdjustmentRow(frame: frame, control: control)
                    .padding(.top, index == 0 ? 0 : index.isMultiple(of: 2) ? AdjustRowMetric.pairSpacing : AdjustRowMetric.rowSpacing)
                if control == .horizontal, let mode = settings.warpMode.inspectorTitle {
                    Text("Controlled by \(mode)")
                        .font(Graphite.Typeface.caption)
                        .foregroundStyle(Graphite.secondaryText)
                        .padding(.top, Graphite.Metric.xs)
                }
            }
        }
    }

    /// Guided Upright and 4-Corner, each a tool on the photograph, with what the one in hand asks for under them and Clear.
    private func warpSection(_ settings: GeometrySettings) -> some View {
        let editor = model.cropEditor
        return VStack(alignment: .leading, spacing: AdjustRowMetric.rowSpacing) {
            HStack(spacing: Graphite.Metric.s) {
                toolButton(isActive: editor.activeTool == .guided, action: { toggleTool(.guided) }) {
                    Text("Guided Upright").frame(maxWidth: .infinity)
                }
                toolButton(isActive: editor.activeTool == .quad, action: { Self.activateQuad(for: frame, model: model) }) {
                    Text("4-Corner").frame(maxWidth: .infinity)
                }
            }
            .revealsEdit(.warp)
            // The line keeps its height with nothing to say, so taking a tool in hand moves nothing under it.
            HStack(alignment: .top, spacing: Graphite.Metric.s) {
                VStack(alignment: .leading, spacing: 2) {
                    if editor.activeTool == .guided {
                        Text("\(guideCount(in: settings.warpMode)) of \(GeometrySettings.WarpMode.guideCount.upperBound) guides")
                            .monospacedDigit()
                        Text("Draw 2 to 4 vertical or horizontal lines on the image")
                    } else if editor.activeTool == .quad {
                        Text("Drag the four corner handles on the photograph")
                    }
                }
                .font(Graphite.Typeface.caption)
                .foregroundStyle(Graphite.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                quietButton("Clear") { model.clearWarp(for: frame) }
                    .disabled(settings.warpMode == .sliders && editor.pendingFirstGuide == nil)
            }
            .frame(minHeight: 22, alignment: .top)
            if let message = editor.validationMessage {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(Graphite.Typeface.caption)
                    .foregroundStyle(Graphite.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func guideCount(in mode: GeometrySettings.WarpMode) -> Int {
        if case .guided(let lines) = mode { return lines.count }
        return model.cropEditor.pendingFirstGuide == nil ? 0 : 1
    }

    private func toggleTool(_ tool: CropTool) {
        model.cropEditor.activeTool = model.cropEditor.activeTool == tool ? .crop : tool
    }

    static func activateQuad(for frame: Frame, model: RollModel) {
        if model.cropEditor.activeTool == .quad {
            model.cropEditor.activeTool = .crop
            return
        }
        let current = model.geometrySettings(for: frame)
        switch current.warpMode {
        case .quad: break
        case .sliders, .guided:
            guard let updated = try? current.settingWarpMode(.quad(CropInteraction.defaultQuad())) else { return }
            model.setGeometry(updated, for: frame)
        }
        model.cropEditor.activeTool = .quad
    }

    private func iconButton(_ symbol: String, help: String, expands: Bool = false, action: @escaping () -> Void) -> some View {
        iconButton(help: help, expands: expands, action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .light))
        }
    }

    private func iconButton(help: String, expands: Bool = false, action: @escaping () -> Void,
                            @ViewBuilder label: () -> some View) -> some View {
        Button(action: action) {
            label()
                .frame(minWidth: 24, maxWidth: expands ? .infinity : nil, minHeight: expands ? 26 : 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(InspectorQuietStyle(radius: Graphite.Metric.segmentRadius))
        .accessibilityLabel(help)
        .help(help)
    }

    private func quietButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: title)
                .font(Graphite.Typeface.caption)
                .padding(.horizontal, 5)
                .frame(height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(InspectorQuietStyle())
    }

    /// A tool's button, the mock's small one: held down while its tool is in hand.
    private func toolButton<Content: View>(isActive: Bool, action: @escaping () -> Void,
                                           @ViewBuilder label: () -> Content) -> some View {
        Button(action: action) { label() }
            .buttonStyle(InspectorButtonStyle(kind: .small, isOn: isActive))
            .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

private struct GeometryAdjustmentRow: View {
    let frame: Frame
    let control: GeometrySettings.Control
    @Environment(RollModel.self) private var model

    var body: some View {
        let gesture = model.lightGestureGeneration
        let slider = ManualAdjustments.Slider.geometry(control)
        let isControlledByWarp = (control == .vertical || control == .horizontal)
            && model.geometrySettings(for: frame).warpMode != .sliders
        let value = Binding(
            get: { model.manualAdjustments(for: frame).value(for: slider) },
            set: { value in
                guard !isControlledByWarp, model.lightGestureGeneration == gesture else { return }
                model.moveGeometrySlider(control, to: value, for: frame)
            }
        )
        ManualAdjustmentRow(spec: .geometry(control), help: slider.adjustmentHelp, value: value,
                            snapshot: model.manualAdjustments(for: frame), gesture: gesture,
                            beginGesture: { model.beginCropAdjusting(for: frame) },
                            endGesture: { model.endCropAdjusting(for: frame) },
                            groupReset: { InspectorMenus.resetGeometry(frame, model: model) },
                            onSliderWriteQueued: { model.queuedLightSliderWrite = (frame.url, gesture, $0) })
            .disabled(isControlledByWarp)
            .revealsEdit(.slider(slider))
    }
}

/// A flip as the mock draws it: two right triangles mirrored across a dashed line, the line the picture turns over on,
/// so Flip horizontally stands its line upright and Flip vertically lays it down. It strokes in the button's own ink,
/// at the weight of the light symbols beside it.
private struct FlipGlyph: View {
    enum Axis { case vertical, horizontal }

    let axis: Axis

    var body: some View {
        ZStack {
            Figure(part: .axis).stroke(style: StrokeStyle(lineWidth: 1.1, lineCap: .round, dash: [1.25, 1.65]))
            Figure(part: .triangles).stroke(style: StrokeStyle(lineWidth: 1.1, lineJoin: .round))
        }
        .frame(width: 15, height: 15)
        .rotationEffect(axis == .vertical ? .zero : .degrees(90))
        .accessibilityHidden(true)
    }

    /// The figure on the mock's 24-unit grid: the line down the middle, and a triangle each side with its square corner
    /// at the foot, against the line.
    private struct Figure: Shape {
        enum Part { case axis, triangles }

        let part: Part

        func path(in rect: CGRect) -> Path {
            let unit = min(rect.width, rect.height) / 24
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: rect.midX + (x - 12) * unit, y: rect.midY + (y - 12) * unit)
            }
            return Path { path in
                switch part {
                case .axis:
                    path.move(to: point(12, 3.6))
                    path.addLine(to: point(12, 20.4))
                case .triangles:
                    path.addLines([point(9.4, 6.8), point(3.4, 17.6), point(9.4, 17.6)])
                    path.closeSubpath()
                    path.addLines([point(14.6, 6.8), point(20.6, 17.6), point(14.6, 17.6)])
                    path.closeSubpath()
                }
            }
        }
    }
}

extension GeometrySettings.AspectRatio {
    /// The aspect as Crop's menu and Edits' Crop line say it.
    var inspectorTitle: String {
        switch self {
        case .original: "Original"
        case .free: "Free"
        case .custom(let width, let height): "\(width):\(height)"
        }
    }
}

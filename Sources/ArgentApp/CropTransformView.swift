import ArgentCore
import ArgentRoll
import SwiftUI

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
            cropSection(settings)
            rotationSection
            transformSection(settings)
            warpSection(settings)
        }
        .disabled(!model.canAdjust(frame))
    }

    private func cropSection(_ settings: GeometrySettings) -> some View {
        VStack(alignment: .leading, spacing: AdjustRowMetric.rowSpacing) {
            InspectorSectionHeader(title: "Crop") {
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
                iconButton("rotate.left", help: "Rotate 90° left (⌘[)", expands: true) {
                    model.rotateCropCounterClockwise(for: frame)
                }
                iconButton("rotate.right", help: "Rotate 90° right (⌘])", expands: true) {
                    model.rotateCropClockwise(for: frame)
                }
                iconButton("arrow.left.and.right.righttriangle.left.righttriangle.right", help: "Flip horizontally", expands: true) {
                    model.flipCropHorizontal(for: frame)
                }
                iconButton("arrow.up.and.down.righttriangle.up.righttriangle.down", help: "Flip vertically", expands: true) {
                    model.flipCropVertical(for: frame)
                }
            }
            .background(Graphite.ink(0.045), in: RoundedRectangle(cornerRadius: 5))
            HStack(spacing: Graphite.Metric.s) {
                GeometryAdjustmentRow(frame: frame, control: .straighten)
                toolButton(isActive: model.cropEditor.activeTool == .level, action: { toggleTool(.level) }) {
                    Label("Level", systemImage: "level").fixedSize()
                }
                .help("Drag along a horizon or vertical edge on the photograph to level it.")
            }
        }
    }

    private func transformSection(_ settings: GeometrySettings) -> some View {
        let count = Self.perspectiveControls.count { settings.value(for: $0) != $0.defaultValue }
        return InspectorGroup(title: "Transform", summary: count == 0 ? "No changes" : InspectorEdits.editCount(count),
                              isOpen: model.isInspectorTransformExpanded, toggle: { model.isInspectorTransformExpanded.toggle() }) {
            VStack(alignment: .leading, spacing: AdjustRowMetric.rowSpacing) {
                ForEach(Self.perspectiveControls, id: \.self) { control in
                    GeometryAdjustmentRow(frame: frame, control: control)
                    if control == .horizontal, let mode = settings.warpMode.inspectorTitle {
                        Text("Controlled by \(mode)")
                            .font(Graphite.Typeface.caption)
                            .foregroundStyle(Graphite.secondaryText)
                    }
                }
            }
        }
    }

    private func warpSection(_ settings: GeometrySettings) -> some View {
        let editor = model.cropEditor
        return InspectorGroup(title: "Warp", summary: settings.warpMode.inspectorTitle ?? "No changes",
                              isOpen: model.isInspectorWarpExpanded, toggle: { model.isInspectorWarpExpanded.toggle() }) {
            VStack(alignment: .leading, spacing: AdjustRowMetric.rowSpacing) {
                HStack(spacing: Graphite.Metric.s) {
                    toolButton(isActive: editor.activeTool == .guided, action: { toggleTool(.guided) }) {
                        Text("Guided Upright").frame(maxWidth: .infinity)
                    }
                    toolButton(isActive: editor.activeTool == .quad, action: { Self.activateQuad(for: frame, model: model) }) {
                        Text("4-Corner").frame(maxWidth: .infinity)
                    }
                }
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
                    quietButton("Clear", action: clearWarp)
                        .disabled(settings.warpMode == .sliders && editor.pendingFirstGuide == nil)
                }
                if let message = editor.validationMessage {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(Graphite.Typeface.caption)
                        .foregroundStyle(Graphite.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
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

    private func clearWarp() {
        let current = model.geometrySettings(for: frame)
        if current.warpMode != .sliders, let updated = try? current.settingWarpMode(.sliders) {
            model.setGeometry(updated, for: frame)
        }
        model.cropEditor.pendingFirstGuide = nil
        model.cropEditor.validationMessage = nil
        model.cropEditor.activeTool = .crop
    }

    private func iconButton(_ symbol: String, help: String, expands: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(Graphite.Typeface.label)
                .frame(minWidth: 24, maxWidth: expands ? .infinity : nil, minHeight: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(InspectorQuietStyle())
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

    private func toolButton<Content: View>(isActive: Bool, action: @escaping () -> Void,
                                           @ViewBuilder label: () -> Content) -> some View {
        Button(action: action) {
            label()
                .font(Graphite.Typeface.caption)
                .padding(.horizontal, 6)
                .frame(height: 24)
                .background(isActive ? Graphite.selection.opacity(0.16) : Graphite.ink(0.045), in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(InspectorQuietStyle())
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
    }
}

struct EditedGeometryControls: View {
    let frame: Frame
    let geometry: GeometrySettings
    let controls: [GeometrySettings.Control]
    @Environment(RollModel.self) private var model

    var body: some View {
        VStack(spacing: 8) {
            if !geometry.crop.isFull {
                let kept = (geometry.crop.width * geometry.crop.height).formatted(.percent.precision(.fractionLength(0)))
                EditedAdjustmentLink(title: "Crop", detail: "\(kept) kept", action: openCrop)
            }
            if geometry.orientation != .identity {
                EditedAdjustmentLink(title: "Orientation", detail: orientationDetail, action: openCrop)
            }
            if let mode = geometry.warpMode.inspectorTitle {
                EditedAdjustmentLink(title: "Warp", detail: mode, action: openCrop)
            }
            ForEach(controls, id: \.self) { control in
                GeometryAdjustmentRow(frame: frame, control: control)
            }
        }
    }

    private var orientationDetail: String {
        let rotation: String? = switch geometry.orientation.quarterTurns {
        case 1: "90° CW"
        case 2: "180°"
        case 3: "90° CCW"
        default: nil
        }
        return [rotation, geometry.orientation.isMirrored ? "Flipped" : nil].compactMap { $0 }.joined(separator: " · ")
    }

    private func openCrop() { model.showInspector(tab: .crop) }
}

private extension GeometrySettings.AspectRatio {
    var inspectorTitle: String {
        switch self {
        case .original: "Original"
        case .free: "Free"
        case .custom(let width, let height): "\(width):\(height)"
        }
    }
}

private extension GeometrySettings.WarpMode {
    var inspectorTitle: String? {
        switch self {
        case .sliders: nil
        case .guided: "Guided Upright"
        case .quad: "4-Corner"
        }
    }
}

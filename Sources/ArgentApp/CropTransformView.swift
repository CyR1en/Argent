import ArgentCore
import ArgentRoll
import SwiftUI

/// Crop and Perspective share the same on-canvas framing controls.
struct CropTransformView: View {
    let frame: Frame
    @Environment(RollModel.self) private var model
    @Environment(\.isCompactAdjustInspector) private var compact
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.valueEntryCommit) private var entryCommit
    @State private var isLeveling = false
    @State private var isEditingAspect = false
    @State private var aspectWidth = ""
    @State private var aspectHeight = ""
    @FocusState private var aspectField: CropSizing.Axis?

    private static let aspectRatios: [GeometrySettings.AspectRatio] = [.original, .free] + GeometrySettings.AspectRatio.presets
    private static let perspectiveControls: [GeometrySettings.Control] = [.vertical, .horizontal, .aspect, .scale, .offsetX, .offsetY]

    var body: some View {
        let settings = model.geometrySettings(for: frame)
        VStack(alignment: .leading, spacing: compact ? 10 : AdjustRowMetric.sectionSpacing) {
            GraphiteSegmented(selection: Binding(get: { model.cropFace }, set: { model.cropFace = $0 }), segments: [
                .init(value: CropFace.crop, title: "Crop", help: "The frame's shape: aspect, rotation, flips and Straighten."),
                .init(value: CropFace.perspective, title: "Perspective", help: "Guided Upright, 4-Corner and the Transform sliders."),
            ], fillsWidth: true)
            .accessibilityLabel("Crop or Perspective")
            switch model.cropFace {
            case .crop:
                cropSection(settings)
                if let message = model.cropEditor.validationMessage, model.cropEditor.activeTool != .level {
                    Label(message, systemImage: "info.circle")
                        .font(Graphite.Typeface.small)
                        .foregroundStyle(Graphite.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                straightenSection
                rotationSection
                options(settings)
            case .perspective:
                warpSection(settings)
                transformSection(settings)
            }
        }
        .disabled(!model.canAdjust(frame))
        .onChange(of: settings) {
            model.cropEditor.validationMessage = nil
            if settings == .identity { isEditingAspect = false }
        }
        .onChange(of: frame.url) {
            isEditingAspect = false
            isLeveling = false
        }
        .onChange(of: model.cropFace) {
            model.cropEditor.validationMessage = nil
            isLeveling = false
            isEditingAspect = false
        }
        // A tool taken in hand elsewhere, by a key or the photograph's menu, brings the face that has its button.
        .onChange(of: model.cropEditor.activeTool, initial: true) { _, tool in
            if let face = tool.face, face != model.cropFace { model.cropFace = face }
        }
    }

    @ViewBuilder private func cropSection(_ settings: GeometrySettings) -> some View {
        let selected = settings.aspectLock
        let sizing = CropSizing(source: model.cropSourceSize(for: frame), settings: settings)
        if isEditingAspect {
            customAspectBar(sizing)
        } else {
            VStack(alignment: .leading, spacing: compact ? AdjustRowMetric.rowSpacing : Graphite.Metric.s) {
                InspectorSectionHeader(title: "Aspect ratio") {
                    aspectMenu(selected)
                    Button { model.swapCropOrientation(for: frame) } label: {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: Graphite.Metric.xs) {
                                Image(systemName: "rectangle.portrait.rotate")
                                Text("Swap").font(Graphite.Typeface.small)
                            }
                            .fixedSize()
                            Image(systemName: "rectangle.portrait.rotate").frame(width: 20)
                        }
                        .font(.system(size: 13))
                        .frame(height: 24)
                        .padding(.horizontal, 3)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(InspectorQuietStyle())
                    .layoutPriority(-1)
                    .accessibilityLabel("Swap crop orientation")
                    .help("Swap crop orientation (X)")
                    .disabled(selected == .square)
                }
                .revealsEdit(.crop)
                CropPresetStrip(selected: selected, canvas: sizing.canvas, select: chooseAspect)
                CropSizeFields(frame: frame, settings: settings)
            }
        }
    }

    private func chooseAspect(_ ratio: GeometrySettings.AspectRatio) {
        isEditingAspect = false
        model.setCropAspectLock(ratio, for: frame)
    }

    private func aspectMenu(_ selected: GeometrySettings.AspectRatio) -> some View {
        let onStrip = CropPresetStrip.choices(for: selected).contains(selected)
        let choices = Self.aspectRatios.contains(selected) ? Self.aspectRatios : Self.aspectRatios + [selected]
        return Menu {
            ForEach(choices, id: \.self) { ratio in
                Button { chooseAspect(ratio) } label: {
                    if ratio == selected {
                        Label(ratio.inspectorTitle, systemImage: "checkmark")
                    } else {
                        Text(verbatim: ratio.inspectorTitle)
                    }
                }
            }
            Divider()
            Button("Custom…") { editAspect(selected) }
        } label: {
            InspectorChipFace(text: onStrip ? "More" : selected.inspectorTitle)
        }
        .graphiteMenu()
        .help("Choose an aspect ratio or enter a custom one.")
        .accessibilityRepresentation {
            Picker("Crop aspect ratio", selection: Binding<GeometrySettings.AspectRatio?>(
                get: { selected },
                set: { ratio in
                    if let ratio { chooseAspect(ratio) } else { editAspect(selected) }
                }
            )) {
                ForEach(choices, id: \.self) { ratio in
                    Text(ratio.inspectorTitle).tag(Optional(ratio))
                }
                Text("Custom…").tag(nil as GeometrySettings.AspectRatio?)
            }
            .pickerStyle(.menu)
            .accessibilityLabel("Crop aspect ratio")
        }
    }

    private func options(_ settings: GeometrySettings) -> some View {
        let editor = model.cropEditor
        let fitHelp = settings.constrainToImage
            ? "The crop adjusts as you straighten to avoid empty corners."
            : "The crop stays fixed as you straighten. Empty corners may show."
        let toggleFit = { model.setConstrainToImage(!model.geometrySettings(for: frame).constrainToImage, for: frame) }
        return VStack(alignment: .leading, spacing: compact ? Graphite.Metric.s : Graphite.Metric.m) {
            HStack {
                Text("Overlay")
                    .font(Graphite.Typeface.label)
                    .foregroundStyle(Graphite.text)
                    .accessibilityHidden(true)
                Spacer(minLength: 0)
                Menu {
                    ForEach(CropGridMode.allCases, id: \.self) { grid in
                        Button { editor.gridMode = grid } label: {
                            if editor.gridMode == grid {
                                Label(grid.title, systemImage: "checkmark")
                            } else {
                                Text(grid.title)
                            }
                        }
                    }
                } label: {
                    InspectorChipFace(text: editor.gridMode.title) {
                        CropGridPreview(mode: editor.gridMode)
                    }
                }
                .graphiteMenu()
                .accessibilityRepresentation {
                    Picker("Crop overlay", selection: Binding(get: { editor.gridMode }, set: { editor.gridMode = $0 })) {
                        ForEach(CropGridMode.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.menu)
                    .accessibilityLabel("Crop overlay")
                }
                .help("Choose a composition guide. Press O to cycle.")
            }
            VStack(alignment: .leading, spacing: Graphite.Metric.xs) {
                HStack {
                    Button(action: toggleFit) {
                        Text("Constrain to image")
                            .font(Graphite.Typeface.label)
                            .foregroundStyle(Graphite.text)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(MaskPressStyle())
                    .focusable(false)
                    .accessibilityHidden(true)
                    InspectorSwitch(title: "Constrain to Image", isOn: settings.constrainToImage, help: fitHelp, action: toggleFit)
                }
                if !compact {
                    Text(fitHelp)
                        .font(Graphite.Typeface.caption)
                        .foregroundStyle(Graphite.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .revealsEdit(.constrainToImage)
        }
    }

    private var straightenSection: some View {
        let editor = model.cropEditor
        let lining = editor.activeTool == .level
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return VStack(spacing: compact ? Graphite.Metric.s : 10) {
            GeometryAdjustmentRow(frame: frame, control: .straighten)
            HStack(spacing: Graphite.Metric.s) {
                toolButton(isActive: isLeveling, action: { isLeveling = true }) {
                    HStack(spacing: 6) {
                        if isLeveling {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "wand.and.stars").accessibilityHidden(true)
                        }
                        Text(isLeveling ? "Finding…" : "Auto")
                    }
                    .frame(maxWidth: .infinity)
                }
                .disabled(isLeveling || editor.isDragging)
                .accessibilityLabel("Auto straighten")
                .help("Detect the horizon in this photo and level it automatically.")
                .task(id: isLeveling) {
                    guard isLeveling else { return }
                    await model.autoStraighten(for: frame)
                    if !Task.isCancelled { isLeveling = false }
                }
                toolButton(isActive: lining, action: {
                    isLeveling = false
                    editor.validationMessage = nil
                    toggleTool(.level)
                }) {
                    HStack(spacing: 6) {
                        Image(systemName: lining ? "checkmark" : "level").accessibilityHidden(true)
                        Text("Draw line")
                    }
                    .frame(maxWidth: .infinity)
                }
                .accessibilityLabel("Draw line")
                .help(lining ? "Stop drawing a reference line (Esc)" : "Drag along a horizon or a vertical edge to straighten the photo.")
            }
            if lining {
                Text(editor.validationMessage ?? "Drag along a horizon or vertical edge.")
                    .font(Graphite.Typeface.small)
                    .foregroundStyle(Graphite.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, compact ? 9 : 11)
        .background(Graphite.ink(0.045), in: shape)
        .overlay { shape.strokeBorder(contrast == .increased ? Graphite.strongBorder : Graphite.border, lineWidth: 1) }
    }

    /// Show the simplified ratio and the source pixels it would retain, using exactly the
    /// framing Apply will use. Typing never edits the photo or adds an undo step.
    private func customAspectBar(_ sizing: CropSizing) -> some View {
        let ratio = CropSizing.customRatio(width: aspectWidth, height: aspectHeight)
        let preview = ratio.flatMap { try? sizing.selecting($0) }
        let apply = {
            guard let ratio, preview != nil else { return }
            chooseAspect(ratio)
        }
        return VStack(alignment: .leading, spacing: compact ? AdjustRowMetric.rowSpacing : Graphite.Metric.s) {
            InspectorSectionHeader(title: "Custom ratio") {
                quietButton("Cancel") { isEditingAspect = false }
                Button("Apply", action: apply)
                    .buttonStyle(InspectorButtonStyle(kind: .small))
                    .disabled(preview == nil)
            }
            HStack(spacing: Graphite.Metric.xs) {
                CropNumberField(axis: .width, isRatio: true, text: $aspectWidth, focus: $aspectField)
                Text(":")
                    .font(Graphite.Typeface.label)
                    .foregroundStyle(Graphite.secondaryText)
                    .frame(width: 24)
                    .accessibilityHidden(true)
                CropNumberField(axis: .height, isRatio: true, text: $aspectHeight, focus: $aspectField)
            }
            .frame(height: CropPresetStrip.height(compact: compact))
            .onSubmit(apply)
            .onExitCommand { isEditingAspect = false }
            Group {
                if let preview, let ratio {
                    let result = CropSizing(source: sizing.source, settings: preview)
                    HStack(spacing: Graphite.Metric.s) {
                        CropRatioSymbol(ratio: ratio, canvas: sizing.canvas, chosen: true)
                        Text(verbatim: ratio.inspectorTitle)
                        Spacer(minLength: 0)
                        if model.nativeCropSize(for: frame) != nil {
                            Text(verbatim: "\(result.pixels.width) × \(result.pixels.height) px")
                        }
                    }
                    .font(Graphite.Typeface.small.monospacedDigit())
                } else {
                    Text(ratio == nil ? "Use whole numbers from 1 to 99,999." : "This ratio won’t fit the photo. Try a less extreme shape.")
                        .font(Graphite.Typeface.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .foregroundStyle(Graphite.secondaryText)
            .frame(minHeight: Graphite.Metric.controlHeight)
        }
        .onChange(of: entryCommit.requests) {
            if preview != nil { apply() } else { entryCommit.rejected?() }
        }
    }

    private func editAspect(_ current: GeometrySettings.AspectRatio) {
        model.cropEditor.validationMessage = nil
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

    private var rotationSection: some View {
        HStack(spacing: compact ? 0 : Graphite.Metric.m) {
            orientationPair("Rotate") {
                iconButton(help: "Rotate 90° left (⌘[)") { model.rotateCropCounterClockwise(for: frame) } label: {
                    Image(systemName: "rotate.left")
                }
                iconButton(help: "Rotate 90° right (⌘])") { model.rotateCropClockwise(for: frame) } label: {
                    Image(systemName: "rotate.right")
                }
            }
            if compact { Spacer().frame(width: Graphite.Metric.l) }
            orientationPair("Flip") {
                iconButton(help: "Flip horizontally") { model.flipCropHorizontal(for: frame) } label: {
                    FlipGlyph(axis: .vertical)
                }
                iconButton(help: "Flip vertically") { model.flipCropVertical(for: frame) } label: {
                    FlipGlyph(axis: .horizontal)
                }
            }
        }
        .revealsEdit(.orientation)
    }

    @ViewBuilder private func orientationPair(_ title: String, @ViewBuilder buttons: () -> some View) -> some View {
        let track = RoundedRectangle(cornerRadius: Graphite.Metric.actionRadius, style: .continuous)
        let controls = HStack(spacing: 2) { buttons() }
            .font(.system(size: 16, weight: .light))
            .padding(2)
            .background(Graphite.ink(0.05), in: track)
            .overlay {
                track.strokeBorder(contrast == .increased ? Graphite.strongBorder : Graphite.border, lineWidth: 1)
                Graphite.border.frame(width: 1, height: 16).allowsHitTesting(false)
            }
        if compact {
            // Lay both pairs on one line, sharing the space left by their labels equally.
            InspectorSectionHeader(title: title).fixedSize()
            controls
        } else {
            VStack(alignment: .leading, spacing: Graphite.Metric.xs) {
                InspectorSectionHeader(title: title)
                controls
            }
        }
    }

    /// The first pair belongs to a placed correction until Clear restores manual tilt.
    private func transformSection(_ settings: GeometrySettings) -> some View {
        let pairSpacing = compact ? 10 : AdjustRowMetric.pairSpacing
        return VStack(alignment: .leading, spacing: 0) {
            if !compact {
                InspectorSectionHeader(title: "Transform") {
                    if settings.warpMode != .sliders {
                        Label("Clear to unlock tilt", systemImage: "lock.fill")
                            .font(Graphite.Typeface.caption)
                            .foregroundStyle(Graphite.secondaryText)
                            .help("Clear the correction to adjust Vertical and Horizontal with the sliders.")
                    }
                }
                .padding(.bottom, AdjustRowMetric.rowSpacing)
            }
            ForEach(Array(Self.perspectiveControls.enumerated()), id: \.element) { index, control in
                GeometryAdjustmentRow(frame: frame, control: control)
                    .padding(.top, index == 0 ? 0 : index.isMultiple(of: 2) ? pairSpacing : AdjustRowMetric.rowSpacing)
            }
        }
    }

    private func warpSection(_ settings: GeometrySettings) -> some View {
        let editor = model.cropEditor
        let count = guideCount(in: settings.warpMode)
        let guided = editor.activeTool == .guided, corners = editor.activeTool == .quad
        let tiltLocked = settings.warpMode != .sliders
        return VStack(alignment: .leading, spacing: AdjustRowMetric.rowSpacing) {
            InspectorSectionHeader(title: compact && tiltLocked ? "Tilt locked" : "On the photo") {
                if guided {
                    Text("\(count) of \(GeometrySettings.WarpMode.guideCount.upperBound) guides")
                        .font(Graphite.Typeface.caption.monospacedDigit())
                        .foregroundStyle(Graphite.secondaryText)
                }
                if tiltLocked || editor.pendingFirstGuide != nil {
                    quietButton("Clear") { model.clearWarp(for: frame) }
                        .accessibilityLabel("Clear perspective correction")
                        .help("Clear guides and corners and restore manual tilt.")
                }
            }
            .frame(minHeight: 22)
            HStack(spacing: Graphite.Metric.s) {
                toolButton(isActive: guided, action: { toggleTool(.guided) }) {
                    PerspectiveToolLabel(title: "Guided Upright", corners: false, active: guided)
                }
                .help("Draw guides along edges that should be horizontal or vertical.")
                toolButton(isActive: corners, action: { Self.activateQuad(for: frame, model: model) }) {
                    PerspectiveToolLabel(title: "4-Corner", corners: true, active: corners)
                }
                .help("Place four handles around a rectangular subject.")
            }
            .revealsEdit(.warp)
            // Reserve two lines so the controls below stay put as guides are placed.
            Group {
                if let message = editor.validationMessage {
                    Label(message, systemImage: "exclamationmark.triangle")
                } else if guided {
                    Text(guideInstruction(count))
                } else if corners {
                    Text("Drag each handle to a corner of a rectangular subject.")
                } else if let mode = settings.warpMode.inspectorTitle {
                    Text("Choose \(mode) to refine the correction, or clear it to adjust tilt manually.")
                } else {
                    Text("Use guides for straight edges or four corners for a rectangle.")
                }
            }
            .font(Graphite.Typeface.caption)
            .foregroundStyle(Graphite.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .topLeading)
        }
    }

    private func guideInstruction(_ count: Int) -> String {
        switch count {
        case 0: "Draw along two edges that should be vertical or horizontal."
        case 1: "Draw a second guide to apply the correction."
        case GeometrySettings.WarpMode.guideCount.upperBound: "Drag the endpoints to refine the four guides."
        default: "Drag the endpoints to refine the guides, or draw another."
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

    private func iconButton(help: String, action: @escaping () -> Void,
                            @ViewBuilder label: () -> some View) -> some View {
        Button(action: action) {
            label()
                .frame(maxWidth: .infinity, minHeight: compact ? 26 : 30)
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

    /// The active tool stays pressed until it releases the canvas.
    private func toolButton<Content: View>(isActive: Bool, action: @escaping () -> Void,
                                           @ViewBuilder label: () -> Content) -> some View {
        Button(action: action) { label() }
            .buttonStyle(InspectorButtonStyle(kind: compact ? .small : .regular, isOn: isActive))
            .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

/// Both faces finish here, in reach even while a validation message makes the editor scroll.
/// Done asks the fields for pending edits before leaving the page, just as Stock Builder's Save does.
struct CropPageActions: ViewModifier {
    let frame: Frame
    @Environment(RollModel.self) private var model
    @Environment(\.isCompactAdjustInspector) private var compact
    @State var finish = Finish()

    /// The fields and the task that leaves the page must read the same answer within
    /// one view update. A second SwiftUI state update would arrive too late.
    @MainActor @Observable final class Finish {
        private(set) var requests = 0
        fileprivate var rejected = false

        func request() {
            rejected = false
            requests += 1
        }
    }

    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            content
                .environment(\.valueEntryCommit, ValueEntryCommit(requests: finish.requests, rejected: { [finish] in finish.rejected = true }))
            actions
                .padding(.horizontal, Graphite.Metric.adjustPadding)
                .padding(.top, compact ? Graphite.Metric.s : Graphite.Metric.m)
                .padding(.bottom, compact ? Graphite.Metric.m : AdjustRowMetric.sectionSpacing)
        }
        .task(id: finish.requests) {
            guard finish.requests > 0 else { return }
            // SwiftUI can start a view task synchronously. Let the field change
            // handlers for this update finish before reading their answer.
            await Task.yield()
            guard !Task.isCancelled, !finish.rejected, model.isCropTabShown, model.shownFrame?.url == frame.url else { return }
            model.exitCropTab(for: frame)
        }
    }

    private var actions: some View {
        let settings = model.geometrySettings(for: frame)
        return HStack(spacing: Graphite.Metric.s) {
            Button { model.resetGeometry(for: frame) } label: {
                Label("Reset crop", systemImage: "arrow.counterclockwise")
                    .labelStyle(.titleAndIcon)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(InspectorButtonStyle())
            .disabled(settings == .identity && model.cropEditor.pendingFirstGuide == nil)
            .help("Reset crop, rotation, flips and perspective.")
            Button(action: finish.request) {
                HStack(spacing: 7) {
                    Text("Done")
                    Image(systemName: "return").font(.system(size: 11, weight: .semibold)).accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(InspectorButtonStyle(kind: .primary))
            .help("Finish cropping (Return)")
        }
        .disabled(!model.canAdjust(frame))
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
            // Canvas gestures update the displayed geometry before committing the undo step.
            get: { model.geometrySettings(for: frame).value(for: control) },
            set: { value in
                guard !isControlledByWarp, model.lightGestureGeneration == gesture else { return }
                model.moveGeometrySlider(control, to: value, for: frame)
            }
        )
        ManualAdjustmentRow(spec: .geometry(control), help: slider.adjustmentHelp, value: value,
                            snapshot: model.manualAdjustments(for: frame), gesture: gesture,
                            beginGesture: {
                                if control == .straighten { model.cropEditor.isAdjustingAngle = true }
                                model.beginCropAdjusting(for: frame)
                            },
                            endGesture: {
                                if control == .straighten { model.cropEditor.isAdjustingAngle = false }
                                model.endCropAdjusting(for: frame, actionName: control == .straighten ? "Straighten" : "Crop & Transform")
                            },
                            groupReset: { InspectorMenus.resetGeometry(frame, model: model) },
                            onSliderWriteQueued: { model.queuedLightSliderWrite = (frame.url, gesture, $0) })
            .disabled(isControlledByWarp)
            .opacity(isControlledByWarp ? 0.55 : 1)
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
        .frame(width: 20, height: 20)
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

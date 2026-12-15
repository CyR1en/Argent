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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The picture Auto was asked about, while it looks: the frame's file as it was on screen at the press.
    @State private var leveling: FrameSourceRequest?
    private var isLeveling: Bool { leveling != nil }
    @State private var isEditingAspect = false
    @State private var aspectWidth = ""
    @State private var aspectHeight = ""
    @FocusState private var aspectField: CropSizing.Axis?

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
                        .font(Graphite.Typeface.caption)
                        .foregroundStyle(Graphite.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .transition(.opacity)
                }
                straightenSection
                VStack(spacing: compact ? 6 : 10) {
                    rotationRow
                    options(settings)
                }
            case .perspective:
                warpSection(settings)
                transformSection(settings)
            }
        }
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: model.cropEditor.validationMessage)
        .disabled(!model.canAdjust(frame))
        .onChange(of: settings) {
            model.cropEditor.validationMessage = nil
            if settings == .identity { isEditingAspect = false }
        }
        .onChange(of: frame.url) {
            isEditingAspect = false
            leveling = nil
        }
        .onChange(of: model.cropFace) {
            model.cropEditor.validationMessage = nil
            leveling = nil
            isEditingAspect = false
        }
        // A tool taken in hand elsewhere, by a key or the photograph's menu, brings the face that has its button.
        .onChange(of: model.cropEditor.activeTool, initial: true) { _, tool in
            if let face = tool.face, face != model.cropFace { model.cropFace = face }
        }
    }

    /// The crop's shape and its size: the tiles choose the one, and the line under them says the other in the photo's own
    /// pixels, where it can be typed.
    @ViewBuilder private func cropSection(_ settings: GeometrySettings) -> some View {
        let selected = settings.aspectLock
        let sizing = CropSizing(source: model.cropSourceSize(for: frame), settings: settings)
        let pixels = sizing.pixels
        // A square stands the way its photo does.
        let isPortrait = pixels.width == pixels.height ? sizing.canvas.height > sizing.canvas.width : pixels.height > pixels.width
        VStack(alignment: .leading, spacing: compact ? AdjustRowMetric.rowSpacing : Graphite.Metric.s) {
            if isEditingAspect {
                customAspectBar(sizing)
            } else {
                InspectorSectionHeader(title: "Aspect") {
                    CropOrientationPair(isPortrait: isPortrait) { model.swapCropOrientation(for: frame) }
                        .disabled(pixels.width == pixels.height)
                }
                .revealsEdit(.crop)
                CropAspectTiles(selected: selected, canvas: sizing.canvas, isPortrait: isPortrait,
                                select: chooseAspect, custom: { editAspect(selected) })
            }
            CropSizeFields(frame: frame, settings: settings)
        }
    }

    private func chooseAspect(_ ratio: GeometrySettings.AspectRatio) {
        isEditingAspect = false
        model.setCropAspectLock(ratio, for: frame)
    }

    @ViewBuilder private func options(_ settings: GeometrySettings) -> some View {
        let editor = model.cropEditor
        let fitHelp = settings.constrainToImage
            ? "The crop adjusts as you straighten to avoid empty corners."
            : "The crop stays fixed as you straighten. Empty corners may show."
        let toggleFit = { model.setConstrainToImage(!model.geometrySettings(for: frame).constrainToImage, for: frame) }
        optionRow("Overlay") {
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
            .help(fitHelp)
            InspectorSwitch(title: "Constrain to Image", isOn: settings.constrainToImage, help: fitHelp, action: toggleFit)
        }
        .frame(height: Self.optionRowHeight)
        .revealsEdit(.constrainToImage)
    }

    /// A line of Crop's foot: its name, and what it sets at the column's trailing edge.
    private static let optionRowHeight: CGFloat = 24

    private func optionRow(_ title: String, @ViewBuilder control: () -> some View) -> some View {
        HStack(spacing: Graphite.Metric.s) {
            Text(verbatim: title)
                .font(Graphite.Typeface.label)
                .foregroundStyle(Graphite.text)
                .accessibilityHidden(true)
            Spacer(minLength: 0)
            control()
        }
        .frame(height: Self.optionRowHeight)
    }

    /// The page's instrument, on a card as Light's Exposure is: the angle over its dial, and at the card's foot the two ways
    /// to find level without turning it by hand. While a line is being drawn the foot says so in their place, so nothing
    /// under the dial moves.
    private var straightenSection: some View {
        let editor = model.cropEditor
        let lining = editor.activeTool == .level
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        let foot: CGFloat = compact ? 28 : 30
        return VStack(spacing: 0) {
            GeometryAdjustmentRow(frame: frame, control: .straighten)
                .padding(.top, compact ? 6 : 9)
                .padding(.bottom, compact ? 2 : 4)
            Graphite.hairline.frame(height: 1).accessibilityHidden(true)
            Group {
                if lining {
                    HStack(spacing: Graphite.Metric.s) {
                        Image(systemName: "level")
                            .font(.system(size: 13, weight: .light))
                            .foregroundStyle(Graphite.selection)
                            .accessibilityHidden(true)
                        // What to do stays on the foot's one line; why Auto came here instead may take a second.
                        Group {
                            if let message = editor.validationMessage {
                                Text(verbatim: message).fixedSize(horizontal: false, vertical: true)
                            } else {
                                Text("Drag along a horizon or edge.").lineLimit(1).minimumScaleFactor(0.85)
                            }
                        }
                        .font(Graphite.Typeface.caption)
                        .foregroundStyle(Graphite.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Button { toggleTool(.level) } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .medium))
                                .frame(width: 22, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(InspectorQuietStyle())
                        .accessibilityLabel("Stop drawing a line")
                        .help("Stop drawing a reference line (Esc)")
                    }
                    .padding(.leading, AdjustRowMetric.dialInset)
                    .padding(.trailing, 6)
                    .padding(.vertical, editor.validationMessage == nil ? 0 : 6)
                    .frame(minHeight: foot)
                    .background(Graphite.selection.opacity(Graphite.isDark ? 0.1 : 0.09))
                    .transition(.opacity)
                } else {
                    HStack(spacing: 0) {
                        Button { leveling = model.pictureSource(for: frame) } label: {
                            HStack(spacing: 6) {
                                if isLeveling {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Image(systemName: "wand.and.stars").accessibilityHidden(true)
                                }
                                Text(isLeveling ? "Finding…" : "Auto")
                            }
                        }
                        .buttonStyle(CardActionStyle(height: foot))
                        .disabled(isLeveling || editor.isDragging)
                        .accessibilityLabel("Auto straighten")
                        .help("Detect the horizon in this photo and level it automatically.")
                        .task(id: leveling) {
                            guard let asked = leveling else { return }
                            await model.autoStraighten(for: frame, source: asked)
                            if !Task.isCancelled { leveling = nil }
                        }
                        Graphite.hairline.frame(width: 1, height: foot).accessibilityHidden(true)
                        Button {
                            leveling = nil
                            editor.validationMessage = nil
                            toggleTool(.level)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "level").accessibilityHidden(true)
                                Text("Draw line")
                            }
                        }
                        .buttonStyle(CardActionStyle(height: foot))
                        .accessibilityLabel("Draw line")
                        .help("Drag along a horizon or an upright edge to straighten the photo.")
                    }
                    .transition(.opacity)
                }
            }
        }
        .background(Graphite.ink(0.045), in: shape)
        .clipShape(shape)
        .overlay { shape.strokeBorder(contrast == .increased ? Graphite.strongBorder : Graphite.border, lineWidth: 1) }
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: lining)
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
        return Group {
            InspectorSectionHeader(title: "Custom ratio") {
                quietButton("Cancel") { isEditingAspect = false }
                Button("Apply", action: apply)
                    .buttonStyle(InspectorButtonStyle(kind: .small))
                    .disabled(preview == nil)
            }
            // Its buttons are taller than Aspect's heading, which this one stands in for.
            .frame(height: InspectorSectionHeader<EmptyView>.height)
            // The two fields and what they give stand where the tiles did, so the page under them stays put.
            VStack(alignment: .leading, spacing: compact ? AdjustRowMetric.rowSpacing : Graphite.Metric.s) {
            HStack(spacing: Graphite.Metric.xs) {
                CropNumberField(axis: .width, isRatio: true, text: $aspectWidth, focus: $aspectField)
                Text(":")
                    .font(Graphite.Typeface.label)
                    .foregroundStyle(Graphite.secondaryText)
                    .frame(width: 16)
                    .accessibilityHidden(true)
                CropNumberField(axis: .height, isRatio: true, text: $aspectHeight, focus: $aspectField)
            }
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
            .frame(minHeight: 20)
            }
            .frame(height: CropAspectTiles.height(compact: compact), alignment: .top)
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

    /// The quarter turns and the two flips on one line, as plain as the lines under it.
    private var rotationRow: some View {
        optionRow("Rotate & flip") {
            HStack(spacing: 2) {
                iconButton(help: "Rotate 90° left (⌘[)") { model.rotateCropCounterClockwise(for: frame) } label: {
                    Image(systemName: "rotate.left")
                }
                iconButton(help: "Rotate 90° right (⌘])") { model.rotateCropClockwise(for: frame) } label: {
                    Image(systemName: "rotate.right")
                }
                Graphite.border.frame(width: 1, height: 14).padding(.horizontal, 5).accessibilityHidden(true)
                iconButton(help: "Flip horizontally") { model.flipCropHorizontal(for: frame) } label: {
                    FlipGlyph(axis: .vertical)
                }
                iconButton(help: "Flip vertically") { model.flipCropVertical(for: frame) } label: {
                    FlipGlyph(axis: .horizontal)
                }
            }
            .font(.system(size: 15, weight: .light))
            // The last glyph, not its box, ends where the column does.
            .padding(.trailing, -5)
        }
        .revealsEdit(.orientation)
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

    /// The two corrections made on the photograph, on a card as Straighten's is: the tools on its face, the one in hand
    /// held down, and at its foot what to do next, which changes in place so the sliders under it stay still.
    private func warpSection(_ settings: GeometrySettings) -> some View {
        let editor = model.cropEditor
        let count = guideCount(in: settings.warpMode)
        let guided = editor.activeTool == .guided, corners = editor.activeTool == .quad
        let tiltLocked = settings.warpMode != .sliders
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        let cell: CGFloat = compact ? 48 : 58
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { toggleTool(.guided) } label: {
                    PerspectiveToolLabel(title: "Guided Upright", corners: false, active: guided)
                }
                .buttonStyle(CardActionStyle(height: cell, isOn: guided))
                .accessibilityAddTraits(guided ? .isSelected : [])
                .help("Draw guides along edges that should be horizontal or vertical.")
                Graphite.hairline.frame(width: 1, height: cell).accessibilityHidden(true)
                Button { Self.activateQuad(for: frame, model: model) } label: {
                    PerspectiveToolLabel(title: "4-Corner", corners: true, active: corners)
                }
                .buttonStyle(CardActionStyle(height: cell, isOn: corners))
                .accessibilityAddTraits(corners ? .isSelected : [])
                .help("Place four handles around a rectangular subject.")
            }
            .revealsEdit(.warp)
            Graphite.hairline.frame(height: 1).accessibilityHidden(true)
            HStack(alignment: .top, spacing: Graphite.Metric.xs) {
                // Two lines, whatever it says.
                Group {
                    if let message = editor.validationMessage {
                        Text(verbatim: message)
                    } else if guided {
                        Text(guideInstruction(count))
                    } else if corners {
                        Text("Drag each handle to a corner of a rectangular subject.")
                    } else if let mode = settings.warpMode.inspectorTitle {
                        Text("Choose \(mode) to refine it, or clear it to tilt by hand.")
                    } else {
                        Text("Draw guides along straight edges, or set four corners of a rectangle.")
                    }
                }
                .font(Graphite.Typeface.caption)
                .foregroundStyle(Graphite.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .topLeading)
                if tiltLocked || editor.pendingFirstGuide != nil {
                    quietButton("Clear") { model.clearWarp(for: frame) }
                        .padding(.top, -3)
                        .padding(.trailing, -5)
                        .accessibilityLabel("Clear perspective correction")
                        .help("Clear guides and corners and restore manual tilt.")
                }
            }
            .padding(.horizontal, AdjustRowMetric.dialInset)
            .padding(.vertical, compact ? 6 : 8)
        }
        .background(Graphite.ink(0.045), in: shape)
        .clipShape(shape)
        .overlay { shape.strokeBorder(contrast == .increased ? Graphite.strongBorder : Graphite.border, lineWidth: 1) }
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
                .frame(width: 28, height: 24)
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
}

/// A tool on a card's face or an action at its foot: its words on the card itself, lit under the pointer, and held down
/// while its tool is in hand. The card's edge is its edge, so two of them side by side are parted by a hairline alone.
struct CardActionStyle: ButtonStyle {
    var height: CGFloat
    var isOn = false

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, height: height, isOn: isOn)
    }

    private struct Face: View {
        let configuration: ButtonStyle.Configuration
        let height: CGFloat
        let isOn: Bool
        @State private var isHovered = false
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .font(Graphite.Typeface.small)
                .lineLimit(1)
                .foregroundStyle(isEnabled ? Graphite.text : Graphite.tertiaryText)
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .background(Graphite.ink(configuration.isPressed ? 0.13 : isOn ? 0.1 : isHovered && isEnabled ? 0.06 : 0))
                .contentShape(Rectangle())
                .onHover { isHovered = $0 }
                .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isHovered)
                .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isOn)
        }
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
                Text("Reset")
                    .frame(minWidth: 44, minHeight: Graphite.Metric.actionHeight)
            }
            .buttonStyle(InspectorButtonStyle())
            .accessibilityLabel("Reset crop")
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
                            layout: control == .straighten ? .dial : .row,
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

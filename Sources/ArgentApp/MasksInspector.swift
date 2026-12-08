import ArgentCore
import ArgentRoll
import SwiftUI

/// The two faces of a selected mask's panel, behind one switch (`MaskEditor.face`): a mask is what it does and where it
/// reaches, and the two are worked on at different times.
enum MaskFace: Hashable, Sendable {
    /// What the mask does: its Amount, its six Light rows and its balance.
    case adjust
    /// Where it reaches: the shapes it is made of, how another is added, Invert and the selected shape's numbers.
    case area
}

/// The Adjust inspector's Masks page: the tiles that start a mask, the frame's masks and the selected mask's
/// panel. The page's Compare and Reset are the inspector's, at its foot. A frame with no mask
/// shows the tiles; one with masks has the tiles in Add's popover, so opening them moves nothing
/// in the list under it, and a choice closes them. Nothing here covers the photograph, and nothing draws glass on the
/// inspector's panel.
struct MasksInspector: View {
    let frame: Frame
    @Environment(RollModel.self) private var model

    /// How many rows the list shows before it scrolls inside itself, with a half row to say there is more.
    static let visibleRows: CGFloat = 4.5
    static let rowSpacing: CGFloat = Graphite.Metric.xs

    var body: some View {
        let editor = model.maskEditor, brush = editor.brush
        // A stroke making its mask or component changes the tab when it lands, not at its press (`MaskBrush.making`).
        let making = brush.making?.frame == frame.url ? brush.making : nil
        let madeMask = making?.target.component == 0 ? making?.target.mask : nil
        let masks = model.masks(for: frame).compactMap { mask in mask.id == madeMask ? nil : brush.shown(mask) }
        VStack(alignment: .leading, spacing: Graphite.Metric.m) {
            if masks.isEmpty {
                MaskPicker(frame: frame)
                guidance
                if let pending = model.brushPendingRow(on: frame) { MaskBrushPendingRow(kind: pending) }
                if editor.tool == .brush { MaskBrushOptions() }
            } else {
                header(count: masks.count)
                guidance
                list(masks)
                // No rule between the list and what follows: the list's rows are tiles of their own, as in the mock.
                if editor.tool == .brush {
                    MaskBrushOptions()
                        .padding(.top, 2)
                }
                if let selected = model.selectedMask(for: frame), selected.id != madeMask {
                    let shown = brush.shown(selected)
                    MaskPanel(frame: frame, mask: shown,
                              selectedComponent: making.map { min($0.before?.component ?? 0, shown.components.count - 1) } ?? editor.componentIndex)
                        .equatable()
                        .id(InspectorDestination.mask(selected.id))
                        .padding(.top, 2)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Masks for this frame")
        // Smart masks: the frame's input picture made ahead of a click, and DA3 kept loaded, while this tab shows.
        .onAppear { model.masksTabAppeared() }
        .task(id: frame.url) { model.masksTabShows(frame) }
        .onDisappear { model.masksTabDisappeared() }
    }

    /// Why no tile is live. The wait for the frame is the picker's own words, under the tiles that wait, and so is a frame
    /// that holds all the masks it can: said in the tab, that line came in between Add and the list as Add's popover opened,
    /// and moved the list the popover is there to leave alone. A tool in
    /// hand says nothing here: the tab stays clean, and how each tool works is left to a tips dialog (the owner,
    /// 2026-11-07).
    @ViewBuilder private var guidance: some View {
        let editor = model.maskEditor
        if editor.tool == nil, model.canAdjust(frame), model.maskCompilerGate(for: frame) == .needsUpdate {
            VStack(alignment: .leading, spacing: Graphite.Metric.s) {
                Text(verbatim: MaskCopy.needsUpdate)
                    .font(Graphite.Typeface.small)
                    .foregroundStyle(Graphite.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Update Automatic Baseline") { model.updateAutomaticBaseline(for: frame) }
                    .buttonStyle(.graphite(.secondary, size: .small))
                    .help("Keep the adjustment values and take this frame's starting point again with the current rendering versions. The picture can change.")
            }
            .accessibilityElement(children: .contain)
        }
    }

    /// When Add's popover was last closed by a press outside it, for `addPressed`.
    @State private var pickerDismissed: Date?

    /// How long after its popover closed a press on Add is taken for the press that closed it.
    static let dismissalWindow: TimeInterval = 0.5

    /// Whether a press on Add opens or closes the tiles: not when the popover has only just closed. A press on Add while its
    /// popover is up is a press outside the popover, which closes it as the press goes down; Add's own action follows as the
    /// press comes up, and toggling then would open the popover the same click had closed.
    static func addToggles(dismissed: Date?, now: Date) -> Bool {
        guard let dismissed else { return true }
        return now.timeIntervalSince(dismissed) > dismissalWindow
    }

    /// How many masks the frame has, and Add, whose popover holds the tiles (`MaskPicker`): over the list and not in it, so
    /// the masks under it stay where they are while a kind is chosen.
    private func header(count: Int) -> some View {
        let editor = model.maskEditor
        return InspectorSectionHeader(title: count == 1 ? "1 mask" : "\(count) masks") {
            Button {
                let toggles = Self.addToggles(dismissed: pickerDismissed, now: Date())
                pickerDismissed = nil
                if toggles { editor.isPickerOpen.toggle() }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .medium))
                        .accessibilityHidden(true)
                    Text("Add")
                }
            }
            .buttonStyle(InspectorButtonStyle(kind: .small, isOn: editor.isPickerOpen))
            .help("Start another mask on this frame")
            .accessibilityLabel("Add mask")
            .accessibilityValue(editor.isPickerOpen ? "Tiles shown" : "")
            .popover(isPresented: Binding(get: { editor.isPickerOpen }, set: { shown in
                // Closed by the popover itself, on a press outside it or Escape; a tile's choice closes it through the editor.
                if !shown, editor.isPickerOpen { pickerDismissed = Date() }
                editor.isPickerOpen = shown
            }), arrowEdge: .bottom) {
                MaskPicker(frame: frame)
                    .padding(Graphite.Metric.m)
                    .frame(width: Graphite.Metric.adjustColumn + 2 * Graphite.Metric.m)
                    .environment(model)
            }
        }
    }

    /// One list for every mask, given as values (`MaskList`), so a write that leaves its rows as they were runs no part of it. A step
    /// of a mask's slider writes no edit at all until its release (`MaskEditor.printedValues`).
    private func list(_ masks: [Mask]) -> some View {
        // A brush waiting for its first stroke has its row at the end (`MaskBrushPendingRow`), a mask row's height.
        let pendingMask = model.brushPendingRow(on: frame).flatMap { if case .mask = $0 { $0 } else { nil } }
        return MaskList(frame: frame, masks: masks, names: masks.map { model.maskName($0.id, for: frame) },
                        statuses: masks.map { model.smartStatus(of: $0, for: frame) }, pending: pendingMask,
                        canAdjust: model.canAdjust(frame), canDuplicate: model.canAddMask(frame))
            .equatable()
    }

    /// The list's height for rows of `heights`: all of them up to `visibleRows`, then a half row to say there is more.
    static func listHeight(_ heights: [CGFloat]) -> CGFloat {
        let whole = Int(Self.visibleRows), shown = heights.prefix(whole + 1)
        var total = shown.prefix(whole).reduce(0, +) + CGFloat(max(0, min(heights.count, whole) - 1)) * Self.rowSpacing
        if heights.count > whole, let next = shown.last { total += Self.rowSpacing + next * (Self.visibleRows - CGFloat(whole)) }
        return total
    }
}

/// The mask list. Focused, it takes Delete, the arrows and Return, as the photograph takes Delete: never a menu's, since a focused
/// slider would pass the key on and delete a mask. Everything it shows is given as values, so the tab's body running again for a write
/// that leaves them as they were runs none of it: its scroll view, key handlers and rows (a mask slider's step laid it out again, G).
private struct MaskList: View, Equatable {
    let frame: Frame
    let masks: [Mask]
    let names: [String]
    let statuses: [SmartRowStatus?]
    let pending: MaskBrushPendingRow.Kind?
    let canAdjust: Bool
    let canDuplicate: Bool
    @Environment(RollModel.self) private var model
    @FocusState private var listFocused: Bool
    /// The list took the keyboard from a click on a row, which scrolls nothing: only Tab's arrival brings the selected row into sight.
    @State private var focusedByPointer = false

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.frame == b.frame && a.masks == b.masks && a.names == b.names && a.statuses == b.statuses && a.pending == b.pending
            && a.canAdjust == b.canAdjust && a.canDuplicate == b.canDuplicate
    }

    var body: some View {
        let editor = model.maskEditor
        let heights = statuses.map(MaskRow.height(for:)) + (pending == nil ? [] : [MaskRow.height])
        let hasKeyboard = listFocused && !focusedByPointer
        let rows = zip(masks, zip(names, statuses)).map { mask, presentation in
            (mask: mask, name: presentation.0, status: presentation.1)
        }
        ScrollViewReader { reader in
            ScrollView(.vertical) {
                VStack(spacing: MasksInspector.rowSpacing) {
                    // What each row shows, given as values, so a write of one mask's slider runs only that mask's row (T9).
                    ForEach(rows, id: \.mask.id) { row in
                        MaskRow(frame: frame, mask: row.mask, name: row.name, canAdjust: canAdjust, canDuplicate: canDuplicate,
                                status: row.status, onMenu: takeKeyboardFromPointer)
                            .equatable()
                            .id(row.mask.id)
                            .simultaneousGesture(TapGesture().onEnded(takeKeyboardFromPointer))
                    }
                    if let pending { MaskBrushPendingRow(kind: pending).id("pending brush") }
                }
            }
            .frame(height: MasksInspector.listHeight(heights))
            .scrollDisabled(CGFloat(heights.count) <= MasksInspector.visibleRows && !statuses.contains { $0?.hasActionLine == true })
            .scrollIndicators(.automatic)
            .focusable()
            .focused($listFocused)
            // No ring round the list and no bar on its row when it has the keyboard: the panel's controls show no focus
            // indicator (the owner, 2026-12-07). The selected row's ring is its selection's, and the arrows move it.
            .focusEffectDisabled()
            .onChange(of: listFocused) { _, focused in if !focused { focusedByPointer = false } }
            // The row that shows the keyboard has to be in sight.
            .onChange(of: hasKeyboard) { _, has in if has, let id = editor.selection?.mask { reader.scrollTo(id) } }
            .accessibilityLabel("Mask list")
            .onChange(of: editor.selection?.mask, initial: true) { _, id in if let id { reader.scrollTo(id) } }
            // Under a workspace sheet the list's keys are the sheet's.
            .onKeyPress(.upArrow) { model.isSheetShown ? .ignored : step(-1) }
            .onKeyPress(.downArrow) { model.isSheetShown ? .ignored : step(1) }
            .onKeyPress(.return) {
                guard !model.isSheetShown, let id = editor.selection?.mask, editor.renaming == nil else { return .ignored }
                editor.renaming = id
                return .handled
            }
            .onKeyPress(.escape) {
                guard !model.isSheetShown else { return .ignored }
                if !editor.escape() { listFocused = false; editor.requestPhotographFocus() }
                return .handled
            }
            .onKeyPress(keys: MaskKeys.delete) { _ in !model.isSheetShown && editor.deleteSelection() ? .handled : .ignored }
        }
    }

    private func step(_ offset: Int) -> KeyPress.Result {
        model.selectMask(by: offset, for: frame)
        return .handled
    }

    /// A click or a right-click on a row gives the list the keyboard, drawing no bar or ring for it.
    private func takeKeyboardFromPointer() {
        focusedByPointer = true
        listFocused = true
    }
}

/// The selected mask's panel, in two faces behind one switch with the overlay beside it (`MaskPanelBar`). Adjust is what
/// the mask does: Amount, the six Light rows in their pairs, and its balance. Area is where it reaches: the shapes it is
/// made of, Add, Subtract and Intersect, Invert, and the numbers of the gradient its handles move. A mask owns the
/// adjustments, Amount and name; its components own only the shape (R1). Each row is the Light page's own
/// (`ManualAdjustmentRow`), with its scrubbing, keys, double-click reset and Option clipping view. A row's gesture
/// writes the print alone until it ends (`RollModel.moveMaskValue`), so a slider's drag runs none of the tab but the
/// dragged row's number; the edit, written once at its end, runs this body, and the parts with menus take what they
/// show as values and compare equal, so they are not built again for it (T9: the tab's menus, rebuilt at each step
/// of a mask slider's drag, cost it most of its refreshes).
private struct MaskPanel: View, Equatable {
    let frame: Frame
    let mask: Mask
    let selectedComponent: Int
    @Environment(RollModel.self) private var model

    /// What the panel shows is these and what its body reads of the model, which observation follows: a write elsewhere in the tab,
    /// or a stroke's press that the tab holds back, does not build its rows again.
    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.frame == b.frame && a.mask == b.mask && a.selectedComponent == b.selectedComponent
    }

    var body: some View {
        let canAdjust = model.canAdjust(frame), name = model.maskName(mask.id, for: frame)
        let editor = model.maskEditor, component = min(selectedComponent, mask.components.count - 1)
        VStack(alignment: .leading, spacing: 0) {
            MaskPanelBar(name: name)
                .equatable()
                .padding(.bottom, AdjustRowMetric.pairSpacing)
            switch editor.face {
            case .adjust:
                // Amount scales everything the mask does, so it comes first.
                VStack(spacing: 0) {
                    amountRow
                    ForEach(Array(ManualAdjustments.Control.allCases.enumerated()), id: \.element) { index, control in
                        lightRow(control)
                            .padding(.top, index.isMultiple(of: 2) ? AdjustRowMetric.pairSpacing : AdjustRowMetric.rowSpacing)
                    }
                    if model.stock(for: frame)?.monochrome == nil {
                        ForEach(Array(MaskBalanceControl.allCases.enumerated()), id: \.element) { index, control in
                            balanceRow(control)
                                .padding(.top, index == 0 ? AdjustRowMetric.pairSpacing : AdjustRowMetric.rowSpacing)
                        }
                    }
                }
                .disabled(!canAdjust)
            case .area:
                VStack(spacing: Graphite.Metric.xs) {
                    ForEach(Array(mask.components.enumerated()), id: \.offset) { index, component in
                        MaskComponentRow(frame: frame, maskID: mask.id, component: component, index: index, canAdjust: canAdjust,
                                         isOnly: mask.components.count == 1)
                            .equatable()
                    }
                    if let pending = model.brushPendingRow(on: frame), case .component = pending { MaskBrushPendingRow(kind: pending) }
                }
                MaskOperationsRow(frame: frame, canAdd: model.canAddComponent(for: frame))
                    .equatable()
                    .padding(.top, AdjustRowMetric.rowSpacing)
                invertRow(isOn: mask.components[component].invert)
                    .disabled(!canAdjust)
                    .padding(.top, AdjustRowMetric.sectionSpacing)
                MaskShapeRows(frame: frame, maskID: mask.id, component: component, shape: mask.components[component].shape)
                    .equatable()
                    .disabled(!canAdjust)
                    .padding(.top, AdjustRowMetric.rowSpacing)
            }
        }
    }

    /// Invert, for the selected shape: the other side of it. A switch on Area's face, since it changes where the mask
    /// reaches and nothing of what it does.
    private func invertRow(isOn: Bool) -> some View {
        HStack {
            Text("Invert")
                .font(Graphite.Typeface.label)
                .foregroundStyle(Graphite.text)
                .accessibilityHidden(true)
            Spacer(minLength: 0)
            InspectorSwitch(title: "Invert", isOn: isOn, help: "Select the other side of this shape. The ' key does too.") {
                model.invertSelectedComponent(for: frame)
            }
        }
        .frame(minHeight: 24)
    }

    // MARK: Amount and Light

    private func beginAdjusting() { model.beginMaskAdjusting(for: frame) }

    private func endAdjusting() { model.endMaskAdjusting(for: frame) }

    /// Amount reads 0 to 200 and is stored as a hundredth of that. The binding reads the edit, which a row's gesture leaves alone
    /// until it ends; the row shows its gesture's own newest value meanwhile (`ManualAdjustmentRow`).
    private var amountRow: some View {
        let id = mask.id
        return ManualAdjustmentRow(spec: .maskAmount,
                                   help: "Scale everything this mask does. At 0 it changes nothing, and at 200 it does twice as much.",
                                   value: Binding(get: { ((model.mask(id, for: frame)?.amount ?? 1) * 100).rounded() },
                                                  set: { model.moveMaskAmount($0 / 100, mask: id, for: frame) }),
                                   snapshot: mask, beginGesture: beginAdjusting, endGesture: endAdjusting)
            .equatable()
    }

    private func balanceRow(_ control: MaskBalanceControl) -> some View {
        let id = mask.id
        return ManualAdjustmentRow(spec: .maskBalance(control), help: control.help,
                                   value: Binding(get: { model.mask(id, for: frame).map { control.value(in: $0.balance) } ?? 0 },
                                                  set: { model.moveMaskBalance(control, to: $0, mask: id, for: frame) }),
                                   snapshot: mask, beginGesture: beginAdjusting, endGesture: endAdjusting)
            .equatable()
    }

    private func lightRow(_ control: ManualAdjustments.Control) -> some View {
        let id = mask.id
        return ManualAdjustmentRow(spec: .light(control, group: .mask), help: control.adjustmentHelp,
                                   value: Binding(get: { model.mask(id, for: frame)?.adjustments.value(for: control) ?? 0 },
                                                  set: { model.moveMaskValue(control, to: $0, mask: id, for: frame) }),
                                   snapshot: mask, beginGesture: beginAdjusting, endGesture: endAdjusting)
            .equatable()
    }
}

/// Add, Subtract and Intersect: each a menu of what to do it with, whose choice puts that tool in hand, and the next
/// drag on the photograph is the new component. Its own view, equal while what it shows is (`MaskPanel`).
private struct MaskOperationsRow: View, Equatable {
    let frame: Frame
    let canAdd: Bool
    @Environment(RollModel.self) private var model

    nonisolated static func == (a: Self, b: Self) -> Bool { a.frame == b.frame && a.canAdd == b.canAdd }

    var body: some View {
        HStack(spacing: Graphite.Metric.xs) {
            ForEach(MaskOperation.allCases, id: \.self) { operation in
                Menu {
                    ForEach([MaskEditor.Tool.linear, .radial], id: \.self) { tool in
                        Button(tool.title) { model.perform(.addShape(tool, operation)) }
                    }
                } label: {
                    MaskOperationFace(title: operation.title)
                }
                .menuStyle(.button)
                .buttonStyle(MaskPressStyle())
                .menuIndicator(.hidden)
                .help("\(operation.title) another shape in this mask")
                .accessibilityLabel("\(operation.title) a shape")
            }
        }
        .disabled(!canAdd)
    }
}

/// Over a selected mask's panel: the switch between its two faces (`MaskFace`), and Overlay, a chip in the overlay's colour
/// with the colours in its right-click menu. Its own view, equal while what it shows is. The mask's name is its row's,
/// selected in the list over this, and is said here only to VoiceOver.
private struct MaskPanelBar: View, Equatable {
    let name: String
    @Environment(RollModel.self) private var model
    @Environment(\.colorSchemeContrast) private var contrast

    nonisolated static func == (a: Self, b: Self) -> Bool { a.name == b.name }

    /// The overlay's chip, a little lower than the switch beside it.
    static let height: CGFloat = 22
    static let facesWidth: CGFloat = 140
    @State private var overlayHovered = false

    var body: some View {
        let editor = model.maskEditor
        HStack(spacing: Graphite.Metric.s) {
            GraphiteSegmented(selection: Binding(get: { editor.face }, set: { editor.face = $0 }), segments: [
                .init(value: MaskFace.adjust, title: "Adjust", accessibilityLabel: "What this mask does",
                      help: "What this mask does: its Amount, Light and balance."),
                .init(value: MaskFace.area, title: "Area", accessibilityLabel: "Where this mask reaches",
                      help: "Where this mask reaches: its shapes, Invert and Feather."),
            ], fillsWidth: true)
            .frame(width: Self.facesWidth)
            Spacer(minLength: 0)
            overlay(editor)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(name)
    }

    /// Overlay, as the mock's chip: a dot in the overlay's colour, lit while the overlay is up and gray while it is not, and the
    /// word, on a light fill. Its colours are in its right-click menu, and Shift-O steps through them.
    private func overlay(_ editor: MaskEditor) -> some View {
        let shape = RoundedRectangle(cornerRadius: Graphite.Metric.segmentRadius, style: .continuous)
        let isOn = editor.isOverlayOn, colour = editor.overlayColour.color
        return Button { editor.setOverlay(on: !editor.isOverlayOn) } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(isOn ? colour : Graphite.ink(0.3))
                    .frame(width: 8, height: 8)
                    .shadow(color: isOn ? colour.opacity(0.6) : .clear, radius: 3)
                    .accessibilityHidden(true)
                Text("Overlay")
            }
            .font(Graphite.Typeface.small)
            .foregroundStyle(Graphite.text)
            .padding(.leading, 7)
            .padding(.trailing, 8)
            .frame(height: Self.height)
            .background(shape.fill(Graphite.ink(overlayHovered ? 0.14 : 0.075)))
            .overlay { if contrast == .increased { shape.strokeBorder(Graphite.strongBorder, lineWidth: 1) } }
            .contentShape(shape)
        }
        .buttonStyle(MaskPressStyle())
        .onHover { overlayHovered = $0 }
        .contextMenu {
            ForEach(MaskOverlayColour.allCases, id: \.self) { choice in
                Toggle(choice.title, isOn: Binding(get: { editor.overlayColour == choice }, set: { _ in editor.overlayColour = choice }))
            }
        }
        .help("Keep this mask's overlay up. O shows or hides it; Shift-O, or a right-click, changes its colour.")
        .accessibilityLabel("Show overlay")
        .accessibilityAddTraits(.isToggle)
        .accessibilityValue(isOn ? "On, \(editor.overlayColour.title)" : "Off")
        .accessibilityAction(named: "Next overlay colour") { editor.overlayColour = editor.overlayColour.next }
        .fixedSize()
    }
}

/// The selected component's gradient as numbers, for a keyboard, under its name on Area's face: what its handles do, and
/// Feather; a smart selection's Feather. While a press
/// on the photograph moves the gradient they follow the print (`MaskEditor.printed`), which with the overlay and
/// the handles is all that does before the release; a view of their own, so the rest of the panel does not. It takes
/// the component's shape as a value and compares equal while that is unchanged. They are built only while Area's face
/// shows: on Adjust's, a step of Amount or a Light slider builds none of its four to six rows (measured, G: each part of
/// the panel rebuilt at a step costs that drag), and a handle dragged on the photograph runs none of the panel.
private struct MaskShapeRows: View, Equatable {
    let frame: Frame
    let maskID: UUID
    let component: Int
    let shape: MaskShape
    @Environment(RollModel.self) private var model

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.frame == b.frame && a.maskID == b.maskID && a.component == b.component && a.shape == b.shape
    }

    var body: some View {
        let shape = model.maskEditor.printedShape(of: maskID, component: component, on: frame) ?? self.shape
        let fields = MaskShapeField.fields(of: shape)
        if !fields.isEmpty {
            VStack(alignment: .leading, spacing: AdjustRowMetric.rowSpacing) {
                InspectorSectionHeader(title: MaskShapeField.heading(of: shape))
                ForEach(Array(fields.enumerated()), id: \.offset) { order, field in
                    row(field, order: order, shape: shape)
                }
            }
            .id(component)
        }
    }

    private func row(_ field: MaskShapeField, order: Int, shape: MaskShape) -> some View {
        let id = maskID, component = component, spec = field.spec(default: field.tool.flatMap { model.placedShape($0, for: frame) }, order: 10 + order)
        return ManualAdjustmentRow(spec: spec, help: field.help,
                                   value: Binding(get: {
                                       // On the row's own resolution, so an untouched field commits no change.
                                       let now = model.maskEditor.printedShape(of: id, component: component, on: frame)
                                           ?? model.mask(id, for: frame)?.components[safe: component]?.shape
                                       return spec.snapped(now.flatMap { field.value(in: $0) } ?? spec.defaultValue)
                                   }, set: { number in
                                       guard let now = model.mask(id, for: frame)?.components[safe: component]?.shape,
                                             let updated = field.setting(number, in: now) else { return }
                                       model.setComponentShape(updated, of: id, component: component, for: frame)
                                   }),
                                   snapshot: shape,
                                   beginGesture: {
                                       model.beginManualGesture(for: frame)
                                       model.maskEditor.shapeRowBegan()
                                   },
                                   endGesture: {
                                       model.maskEditor.shapeRowEnded()
                                       model.endManualGesture(for: frame, actionName: MaskShapeField.actionName(of: shape))
                                   })
    }
}

/// A press on a control that draws its own face and its own disabled look: `.plain` dims a disabled control again over that, which took
/// words held at 4.5 to 1 down to 2.5 (measured on screen, Middle gray Dark, task R).
struct MaskPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// Add, Subtract or Intersect's face: the three share the column's width, which a `MenuFace` apiece would not
/// fit, and are drawn plainly on the inspector's panel.
private struct MaskOperationFace: View {
    let title: String
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Graphite.Metric.segmentRadius, style: .continuous)
        let edge = contrast == .increased ? Graphite.strongBorder : Graphite.ink(0.1)
        HStack(spacing: Graphite.Metric.xs) {
            Text(verbatim: title)
                .font(Graphite.Typeface.small)
                .foregroundStyle(isEnabled ? Graphite.text : Graphite.tertiaryText)
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(isEnabled ? Graphite.secondaryText : Graphite.tertiaryText)
                .accessibilityHidden(true)
        }
        // The mock's small button: 24 points, 6 round.
        .frame(maxWidth: .infinity, minHeight: 24)
        .background(shape.fill(Graphite.ink(isEnabled ? 0.055 : MaskTileStyle.disabledInk)))
        // A tile that cannot be used, as `MaskTileStyle` draws one: dimmed by its edge and its words, which still read at 4.5 to 1.
        .overlay {
            shape.strokeBorder(edge, style: StrokeStyle(lineWidth: 1, dash: isEnabled ? [] : MaskTileStyle.disabledDash))
        }
        .contentShape(shape)
    }
}

/// A small check in the theme's own colours: Graphite has no accent for a system checkbox to draw in.
struct MaskCheck: View {
    let title: String
    let isOn: Bool
    let help: String
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: isOn ? "checkmark.square" : "square")
                    .font(.system(size: 13, weight: .light))
                    .foregroundStyle(!isEnabled ? Graphite.tertiaryText : isOn ? Graphite.text : Graphite.secondaryText)
                    .accessibilityHidden(true)
                Text(verbatim: title)
                    .font(Graphite.Typeface.small)
                    .foregroundStyle(isEnabled ? Graphite.text : Graphite.tertiaryText)
                    .fixedSize()
            }
            .frame(minHeight: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(MaskPressStyle())
        .help(help)
        .accessibilityLabel(title)
        .accessibilityAddTraits(.isToggle)
        .accessibilityValue(isOn ? "On" : "Off")
    }
}

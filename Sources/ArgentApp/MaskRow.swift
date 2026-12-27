import ArgentCore
import ArgentRoll
import SwiftUI

enum MaskBalanceControl: CaseIterable, Hashable {
    case warmth, magenta

    var title: String {
        switch self {
        case .warmth: "Warmth"
        case .magenta: "Magenta"
        }
    }

    var help: String {
        switch self {
        case .warmth: "Print the mask’s part of the frame warmer or cooler, as Lab balance does the whole frame."
        case .magenta: "Print the mask’s part of the frame toward magenta or green, as Lab balance does the whole frame."
        }
    }

    init?(named name: String) {
        guard let control = Self.allCases.first(where: { $0.title.lowercased() == name.lowercased() }) else { return nil }
        self = control
    }

    func value(in balance: MaskBalance) -> Float {
        switch self {
        case .warmth: balance.warmth
        case .magenta: balance.magenta
        }
    }

    func setting(_ value: Float, in balance: MaskBalance) -> MaskBalance {
        var result = balance
        switch self {
        case .warmth: result.warmth = value
        case .magenta: result.magenta = value
        }
        return result
    }
}

enum MaskSummary {
    static func title(of shape: MaskShape) -> String {
        switch shape {
        case .linear: "Linear"
        case .radial: "Radial"
        case .brush: "Brush"
        case .smart(let selection): selection.kind.rawValue.capitalized
        }
    }

    static func line(for mask: Mask) -> String {
        let moved = movedLight(mask) + movedBalance(mask)
        if moved.isEmpty {
            let more = mask.components.count - 1
            let title = mask.components.first.map { component -> String in
                switch component.shape {
                case .linear, .radial: "\(title(of: component.shape)) gradient"
                case .brush: "Brush strokes"
                case .smart: title(of: component.shape)
                }
            } ?? "Mask"
            return more > 0 ? "\(title) and \(more) more" : title
        }
        let amount = (mask.amount * 100).rounded()
        return (moved + (amount == 100 ? [] : ["Amount \(AdjustmentSliderSpec.maskAmount.formatted(amount))"])).joined(separator: ", ")
    }

    private static func movedLight(_ mask: Mask) -> [String] {
        ManualAdjustments.Control.allCases.compactMap { control in
            let value = mask.adjustments.value(for: control)
            return value == 0 ? nil : "\(control.title) \(AdjustmentSliderSpec.light(control).formatted(value))"
        }
    }

    private static func movedBalance(_ mask: Mask) -> [String] {
        MaskBalanceControl.allCases.compactMap { control in
            let value = control.value(in: mask.balance)
            return value == 0 ? nil : "\(control.title) \(AdjustmentSliderSpec.maskBalance(control).formatted(value))"
        }
    }

    static func spoken(_ mask: Mask, isSelected: Bool, status: SmartRowStatus?) -> String {
        (isSelected ? "Selected, " : "") + (mask.isEnabled ? "on, " : "off, ") + (status?.text ?? line(for: mask))
    }
}

struct MaskRow: View, Equatable {
    let frame: Frame
    let mask: Mask
    let name: String
    let canAdjust: Bool
    let canDuplicate: Bool
    var status: SmartRowStatus? = nil
    var onMenu: (() -> Void)? = nil
    @Environment(RollModel.self) private var model
    @State private var isHovered = false
    @State private var draftName = ""
    @FocusState private var nameFocused: Bool

    static let height: CGFloat = 44
    static let actionLineHeight: CGFloat = 34

    static func height(for status: SmartRowStatus?) -> CGFloat { height + (status?.hasActionLine == true ? actionLineHeight : 0) }

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.frame == b.frame && a.mask == b.mask && a.name == b.name && a.canAdjust == b.canAdjust && a.canDuplicate == b.canDuplicate
            && a.status == b.status
    }

    static let radius: CGFloat = 9
    static let leading: CGFloat = 8
    static let restInk = 0.035, hoverInk = 0.055, selectedInk = 0.07

    var body: some View {
        let editor = model.maskEditor, isSelected = editor.selection?.mask == mask.id
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            line(editor: editor)
                .frame(height: Self.height)
            if let status, status.hasActionLine { actionLine(status) }
        }
        .padding(.leading, Self.leading)
        .padding(.trailing, 2)
        .frame(height: Self.height(for: status), alignment: .top)
        .background { shape.fill(Graphite.ink(isSelected ? Self.selectedInk : isHovered ? Self.hoverInk : Self.restInk)) }
        .overlay(alignment: .topLeading) {
            if isSelected {
                Capsule().fill(Graphite.selection).frame(width: 2.5, height: 18).padding(.leading, 2).padding(.top, (Self.height - 18) / 2).allowsHitTesting(false)
            }
        }
        .rowMenu(isActive: editor.renaming != mask.id, onOpen: { select(); onMenu?() }, entries: menuEntries)
        .contentShape(shape)
        .onTapGesture { select() }
        .onHover { over in
            isHovered = over
            if over {
                editor.hover = .mask(mask.id)
            } else if editor.hover == .mask(mask.id) {
                editor.hover = nil
            }
        }
        .onDisappear { if editor.hover == .mask(mask.id) { editor.hover = nil } }
        .help(status.map { $0.detail ?? $0.text } ?? MaskSummary.line(for: mask))
        .accessibilityElement(children: editor.renaming == mask.id ? .contain : .ignore)
        .accessibilityLabel("\(name) mask")
        .accessibilityValue(MaskSummary.spoken(mask, isSelected: isSelected, status: status))
        .accessibilityHint("Selects this mask. Its Amount and adjustments are in the panel after the list.")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { select() }
        .accessibilityActions {
            if canAdjust {
                Button(mask.isEnabled ? "Turn off" : "Turn on", action: toggle)
                Button("Invert") { select(); model.invertSelectedComponent(for: frame) }
                // A turn later: focus asked for inside the accessibility action's own turn does not take, and the field closes.
                Button("Rename") {
                    select()
                    DispatchQueue.main.async { editor.renaming = mask.id }
                }
                if canDuplicate { Button("Duplicate") { model.duplicateMask(mask.id, for: frame) } }
                Button("Delete") { model.deleteMask(mask.id, for: frame) }
            }
        }
        .modifier(SmartRowActions(actions: (status?.actions ?? []).filter { $0 == .cancel || canAdjust }) { model.perform($0, on: mask.id, for: frame) })
    }

    private func line(editor: MaskEditor) -> some View {
        HStack(spacing: Graphite.Metric.s) {
            switchButton
            if status?.hasActionLine != true { thumbnail }
            VStack(alignment: .leading, spacing: 1) {
                if editor.renaming == mask.id {
                    nameField
                } else {
                    Text(verbatim: name)
                        .font(Graphite.Typeface.label.weight(.medium))
                        .foregroundStyle(mask.isEnabled ? Graphite.text : Graphite.secondaryText)
                        .lineLimit(1)
                }
                if let status {
                    HStack(spacing: 4) {
                        Text(verbatim: status.text)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .font(Graphite.Typeface.caption)
                    .foregroundStyle(status.isBusy ? Graphite.text : Graphite.secondaryText)
                } else {
                    Text(verbatim: MaskSummary.line(for: mask))
                        .font(Graphite.Typeface.caption)
                        .foregroundStyle(Graphite.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if status?.actions.contains(.cancel) == true {
                cancelButton
            } else {
                menu(name: name)
            }
        }
    }

    private var cancelButton: some View {
        Button { model.perform(.cancel, on: mask.id, for: frame) } label: {
            Image(systemName: "xmark")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Graphite.secondaryText)
                .frame(width: 24, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(SmartRowStatus.Action.cancel.help)
        .accessibilityLabel("Cancel")
    }

    private func actionLine(_ status: SmartRowStatus) -> some View {
        HStack(spacing: Graphite.Metric.xs) {
            ForEach(status.actions.filter { $0 != .cancel }, id: \.self) { action in
                Button(action.title) { model.perform(action, on: mask.id, for: frame) }
                    .buttonStyle(.graphite(.secondary, size: .small))
                    .help(action.help)
                    .disabled(!canAdjust)
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, 18 + Graphite.Metric.s)
        .frame(height: Self.actionLineHeight - 4, alignment: .top)
    }

    private func select() {
        model.maskEditor.selection = MaskEditor.Selection(mask: mask.id, component: nil)
    }

    private func toggle() { model.setMaskEnabled(!mask.isEnabled, mask: mask.id, for: frame) }

    private var switchButton: some View {
        Button(action: toggle) {
            Image(systemName: mask.isEnabled ? "eye" : "eye.slash")
                .font(.system(size: 13, weight: .light))
                .foregroundStyle(mask.isEnabled ? Graphite.text : Graphite.secondaryText)
                .frame(width: 18, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canAdjust)
        .help(mask.isEnabled ? "Turn this mask off. It stays as it is." : "Turn this mask on.")
    }

    @ViewBuilder private var thumbnail: some View {
        let busy = status?.isBusy == true
        let picture = busy ? nil : model.maskEditor.overlay.thumbnail(of: mask.components, portrait: frame.info.isPortrait,
                                                                       geometry: model.geometrySettings(for: frame))
        ZStack {
            RoundedRectangle(cornerRadius: Graphite.Metric.thumbnailRadius, style: .continuous).fill(Graphite.well)
            if busy {
                if let progress = status?.progress {
                    ProgressView(value: progress).progressViewStyle(.circular).controlSize(.mini)
                } else {
                    ProgressView().controlSize(.mini)
                }
            } else if let picture {
                Image(decorative: picture, scale: 2)
                    .resizable()
                    .renderingMode(.template)
                    .aspectRatio(contentMode: .fit)
                    .foregroundStyle(Graphite.text)
                    .opacity(mask.isEnabled ? 1 : 0.5)
            }
        }
        .frame(width: 36, height: 24)
        .clipShape(RoundedRectangle(cornerRadius: Graphite.Metric.thumbnailRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Graphite.Metric.thumbnailRadius, style: .continuous)
                .strokeBorder(Graphite.border, lineWidth: 1)
        }
        .accessibilityHidden(true)
    }

    private var nameField: some View {
        TextField("Mask name", text: $draftName)
            .textFieldStyle(.plain)
            .font(Graphite.Typeface.label)
            .foregroundStyle(Graphite.text)
            .focused($nameFocused)
            .focusEffectDisabled()
            // The field's prompt is no label of VoiceOver's.
            .accessibilityLabel("Mask name")
            .onAppear {
                draftName = name
                nameFocused = true
            }
            .onSubmit(commitName)
            .onChange(of: nameFocused) { _, focused in if !focused { commitName() } }
            .onKeyPress(.escape) {
                model.maskEditor.renaming = nil
                return .handled
            }
    }

    private func commitName() {
        guard model.maskEditor.renaming == mask.id else { return }
        model.maskEditor.renaming = nil
        model.renameMask(mask.id, to: draftName, for: frame)
    }

    private func menuEntries() -> [MenuEntry] {
        InspectorMenus.maskRow(mask, frame: frame, canAdjust: canAdjust, canDuplicate: canDuplicate, model: model)
    }

    private func menu(name: String) -> some View {
        Menu {
            MenuEntries(make: menuEntries)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .light))
                .foregroundStyle(Graphite.secondaryText)
                .frame(width: 24, height: 28)
                .contentShape(Rectangle())
        }
        .graphiteMenu()
        .disabled(!canAdjust)
        .opacity(isHovered ? 1 : 0)
        .help("Rename, invert, duplicate or delete \(name)")
        .accessibilityLabel("\(name) actions")
    }
}

struct MaskComponentRow: View, Equatable {
    let frame: Frame
    let maskID: UUID
    let component: MaskComponent
    let index: Int
    let canAdjust: Bool
    var isOnly = false
    @Environment(RollModel.self) private var model
    @State private var isHovered = false

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.frame == b.frame && a.maskID == b.maskID && a.component == b.component && a.index == b.index && a.canAdjust == b.canAdjust
            && a.isOnly == b.isOnly
    }

    static let height: CGFloat = 30
    static let radius = Graphite.Metric.actionRadius
    static let leading: CGFloat = 9

    var body: some View {
        let editor = model.maskEditor, isSelected = editor.selection?.mask == maskID && editor.selection?.component == index
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        let title = MaskSummary.title(of: component.shape) + (component.invert ? ", inverted" : "")
        HStack(spacing: Graphite.Metric.s) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .light))
                .foregroundStyle(isSelected && !isOnly ? Graphite.selection : Graphite.secondaryText)
                .frame(width: 18)
                .accessibilityHidden(true)
            Text(verbatim: title)
                .font(Graphite.Typeface.label.weight(isSelected && !isOnly ? .medium : .regular))
                .foregroundStyle(Graphite.text)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: component.operation.symbol)
                .font(.system(size: 11, weight: .light))
                .foregroundStyle(Graphite.secondaryText)
                .help(component.operation.title)
                .accessibilityHidden(true)
            menu
        }
        .padding(.leading, Self.leading)
        .padding(.trailing, 4)
        .frame(height: Self.height)
        .background { shape.fill(Graphite.ink(isSelected && !isOnly ? MaskRow.selectedInk : isHovered ? MaskRow.hoverInk : 0.045)) }
        .rowMenu(onOpen: select, entries: menuEntries)
        .contentShape(shape)
        .onTapGesture { select() }
        .onHover { over in
            isHovered = over
            if over {
                editor.hover = .component(maskID, index)
            } else if editor.hover == .component(maskID, index) {
                editor.hover = nil
            }
        }
        .onDisappear { if editor.hover == .component(maskID, index) { editor.hover = nil } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue((isSelected ? "Selected, " : "") + component.operation.title)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { select() }
        .accessibilityActions {
            if canAdjust {
                Button("Invert") { select(); model.invertSelectedComponent(for: frame) }
                if index > 0 {
                    ForEach(MaskOperation.allCases.filter { $0 != component.operation }, id: \.self) { operation in
                        Button("Change to \(operation.title)") { model.setComponentOperation(operation, component: index, of: maskID, for: frame) }
                    }
                }
                Button("Remove") { model.removeComponent(index, of: maskID, for: frame) }
            }
        }
    }

    private var symbol: String {
        switch component.shape {
        case .linear: MaskTile.linear.symbol
        case .radial: MaskTile.radial.symbol
        case .brush: MaskTile.brush.symbol
        case .smart(let selection): selection.kind.tile.symbol
        }
    }

    private func select() {
        model.maskEditor.selection = MaskEditor.Selection(mask: maskID, component: index)
    }

    private func menuEntries() -> [MenuEntry] {
        InspectorMenus.componentRow(component, index: index, of: maskID, frame: frame, canAdjust: canAdjust, model: model)
    }

    private var menu: some View {
        Menu {
            MenuEntries(make: menuEntries)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .light))
                .foregroundStyle(Graphite.secondaryText)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .graphiteMenu()
        .disabled(!canAdjust)
        .help("Invert or remove this component")
        .accessibilityLabel("Actions")
    }
}

private struct SmartRowActions: ViewModifier {
    let actions: [SmartRowStatus.Action]
    let perform: (SmartRowStatus.Action) -> Void

    func body(content: Content) -> some View {
        actions.reduce(AnyView(content)) { view, action in
            AnyView(view.accessibilityAction(named: action.title) { perform(action) })
        }
    }
}

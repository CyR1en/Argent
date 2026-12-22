import AppKit
import SwiftUI

/// A text field that takes a value set by an accessibility client as it takes one typed. SwiftUI's own shows such a value and
/// never writes its binding, so the field and the model disagree. The field ends every entry showing what the binding holds.
struct EntryField: NSViewRepresentable {
    let label: String
    @Binding var text: String
    var isBordered = false
    var color: Color = .primary
    var onSubmit: () -> Void = {}

    init(_ label: String, text: Binding<String>, isBordered: Bool = false, color: Color = .primary, onSubmit: @escaping () -> Void = {}) {
        self.label = label
        _text = text
        self.isBordered = isBordered
        self.color = color
        self.onSubmit = onSubmit
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> EntryTextField {
        let field = EntryTextField(string: text)
        field.delegate = context.coordinator
        field.onAccessibilityValue = { [weak coordinator = context.coordinator, weak field] in
            guard let coordinator, let field else { return }
            coordinator.write(field)
            coordinator.finish(field)
        }
        field.isBezeled = isBordered
        field.bezelStyle = .roundedBezel
        field.drawsBackground = isBordered
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.placeholderString = isBordered ? label : nil
        field.setAccessibilityLabel(label)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: EntryTextField, context: Context) {
        let coordinator = context.coordinator, environment = context.environment
        coordinator.entry = self
        if text != coordinator.known {
            coordinator.known = text
            if field.stringValue != text { field.stringValue = text }
        }
        field.isEnabled = environment.isEnabled
        if !environment.isEnabled {
            // A develop turns its settings off, however it was started. A number typed out of range settles on the one it uses.
            // SwiftUI may already have turned the field off, which ends its editing without the delegate hearing of it.
            field.abortEditing()
            coordinator.finish(field)
        }
        field.textColor = NSColor(color)
        field.alignment = switch environment.multilineTextAlignment {
        case .leading: .natural
        case .center: .center
        case .trailing: .right
        }
        if let font = environment.font {
            let resolved = font.resolve(in: environment.fontResolutionContext).ctFont as NSFont
            if field.font != resolved { field.font = resolved }
        }
    }

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        fileprivate(set) var entry: EntryField
        fileprivate var known: String

        fileprivate init(_ entry: EntryField) {
            self.entry = entry
            known = entry.text
        }

        fileprivate func write(_ field: NSTextField) {
            entry.text = field.stringValue
            known = entry.text
        }

        fileprivate func finish(_ field: NSTextField) {
            if field.stringValue != entry.text { field.stringValue = entry.text }
        }

        func controlTextDidChange(_ notification: Notification) {
            (notification.object as? NSTextField).map(write)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            (notification.object as? NSTextField).map(finish)
            if notification.userInfo?["NSTextMovement"] as? Int == NSTextMovement.return.rawValue { entry.onSubmit() }
        }
    }
}

final class EntryTextField: NSTextField {
    fileprivate var onAccessibilityValue: (() -> Void)?

    override class var cellClass: AnyClass? {
        get { Cell.self }
        set { super.cellClass = newValue }
    }

    private final class Cell: NSTextFieldCell {
        override func setAccessibilityValue(_ value: Any?) {
            super.setAccessibilityValue(value)
            guard let field = controlView as? EntryTextField else { return }
            // AppKit can leave the text being edited as it was.
            if let text = value as? String, field.stringValue != text { field.stringValue = text }
            field.onAccessibilityValue?()
        }
    }
}

import AppKit
import ArgentCore
import ArgentRoll
import Foundation
import SwiftUI
import Testing
@testable import ArgentApp

@Suite struct LocalizedNumberEntryTests {
    @Test(arguments: ["sv_SE", "fi_FI", "nb_NO", "ar_EG", "fa_IR"])
    func exposureAcceptsItsFormattedValue(locale identifier: String) {
        let locale = Locale(identifier: identifier)
        let style = FloatingPointFormatStyle<Float>.number
            .precision(.fractionLength(2)).sign(strategy: .always(includingZero: false)).locale(locale)
        for value: Float in [-1.25, 0, 1.25] {
            let text = value.formatted(style)
            #expect(ManualAdjustmentNumberInput.resolve(text, control: .exposure,
                startingAt: .identity, current: .identity, locale: locale) == .value(value), "\(identifier) \(text)")
        }
    }

    @Test func localizedEditsStillValidateTheWholeValueBeforeSnapping() {
        let locale = Locale(identifier: "ar_EG")
        let style = FloatingPointFormatStyle<Float>.number
            .precision(.fractionLength(3)).sign(strategy: .always(includingZero: false)).locale(locale)
        let edited = Float(-1.256).formatted(style)
        #expect(ManualAdjustmentNumberInput.resolve(" \(edited) ", control: .exposure,
            startingAt: .identity, current: .identity, locale: locale) == .value(-1.26))
        for text in [edited + "x", edited + "\0x", edited + "٫٠", Float(5.001).formatted(style)] {
            #expect(ManualAdjustmentNumberInput.resolve(text, control: .exposure,
                startingAt: .identity, current: .identity, locale: locale) == .invalid, "\(text)")
        }
    }

    @Test(arguments: ["sv_SE", "ar_EG", "fa_IR"])
    func exposureStillAcceptsASCII(locale identifier: String) {
        let locale = Locale(identifier: identifier)
        for (text, value) in [("-1.25", Float(-1.25)), ("+1.25", 1.25)] {
            #expect(ManualAdjustmentNumberInput.resolve(text, control: .exposure,
                startingAt: .identity, current: .identity, locale: locale) == .value(value), "\(identifier) \(text)")
        }
    }

    @Test func untouchedLocalizedStockFieldKeepsItsInheritedWeight() {
        let locale = Locale(identifier: "ar_EG")
        let initial = CustomStockSpec(base: .monochrome)
        var recipe = initial
        let red = StockBuilderControl.monochromeMix(0)
        let spec = red.slider(foundation: initial, base: nil)
        let value = red.value(in: initial, base: nil)
        let text = value.formatted(.number.precision(.fractionLength(spec.fractionDigits)).locale(locale))
        #expect(text == "٢٦")
        #expect(value != spec.snapped(value))

        var entry = (snapshot: initial, wasEdited: false)
        let result = ManualAdjustmentNumberInput.resolve(text, spec: spec,
            entry: entry, current: recipe, locale: locale)
        #expect(result != .invalid && result != .superseded)
        if case .value(let stepped) = result { red.set(stepped, in: &recipe, base: nil) }
        #expect(recipe.monochromeMixer == nil)
        #expect(red.value(in: recipe, base: nil) == value)

        entry.wasEdited = true
        #expect(ManualAdjustmentNumberInput.resolve(text, spec: spec,
            entry: entry, current: recipe, locale: locale) == .value(26))
        #expect(ManualAdjustmentNumberInput.resolve("٢٦٫٤", spec: spec,
            entry: entry, current: recipe, locale: locale) == .value(26))
        #expect(ManualAdjustmentNumberInput.resolve("١٠١", spec: spec,
            entry: entry, current: recipe, locale: locale) == .invalid)

        recipe.contrast = 1.25
        for wasEdited in [false, true] {
            entry.wasEdited = wasEdited
            #expect(ManualAdjustmentNumberInput.resolve(text, spec: spec,
                entry: entry, current: recipe, locale: locale) == .superseded)
        }
    }

    @MainActor @Test func retypingDisplayedStockWeightAppliesIt() throws {
        let initial = CustomStockSpec(base: .monochrome)
        var recipe = initial
        let red = StockBuilderControl.monochromeMix(0)
        let spec = red.slider(foundation: initial, base: nil)
        let text = spec.formatted(red.value(in: initial, base: nil))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-stock-entry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = RollModel(bookmarks: BookmarkStore(file: folder.appendingPathComponent("bookmarks.json"), securityScoped: false),
                              stocksDirectory: folder, decisions: AutoDecisionStore(library: folder), flagStore: FlagStore(library: folder),
                              recipeLibrary: folder, previewCache: folder.appendingPathComponent("Previews"), digestsFile: nil,
                              presetStore: PresetStore(folder: folder.appendingPathComponent("Presets")))

        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView:
            ManualAdjustmentRow(spec: spec, help: red.help,
                                value: Binding(get: { red.value(in: recipe, base: nil) }, set: { red.set($0, in: &recipe, base: nil) }),
                                snapshot: initial, beginGesture: {}, endGesture: {})
                .environment(model))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        updateViews()
        let field = try #require(numberField(in: host))

        let otherWindow = NSWindow(contentRect: window.frame, styleMask: [.titled], backing: .buffered, defer: false)
        otherWindow.isReleasedWhenClosed = false
        defer { otherWindow.close() }
        let otherField = NSTextField(string: "Other")
        otherWindow.contentView = otherField

        for (replaceText, editOtherField) in [(false, false), (true, false), (false, true)] {
            try #require(window.makeFirstResponder(field))
            updateViews()
            let editor = try #require(field.currentEditor() as? NSTextView)
            #expect(editor.string == text)
            if replaceText {
                editor.insertText(text, replacementRange: NSRange(location: 0, length: text.utf16.count))
                #expect(editor.string == text)
            }
            if editOtherField {
                try #require(otherWindow.makeFirstResponder(otherField))
                let otherEditor = try #require(otherField.currentEditor() as? NSTextView)
                otherEditor.insertText("Edited", replacementRange: NSRange(location: 0, length: otherEditor.string.utf16.count))
                #expect(otherEditor.string == "Edited")
            }
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            updateViews()
            #expect(field.currentEditor() == nil)

            if replaceText {
                #expect(recipe.monochromeMixer?[0] == 0.26)
                recipe = initial
            } else {
                #expect(recipe.monochromeMixer == nil)
            }
        }
    }

    @MainActor private func numberField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField { return field }
        return view.subviews.lazy.compactMap { numberField(in: $0) }.first
    }

    @MainActor private func updateViews() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
    }
}

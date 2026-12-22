import AppKit
import ArgentCore
import ArgentRoll
import SwiftUI
import Testing
@testable import ArgentApp

@MainActor @Observable private final class Draft {
    var output = OutputSettings(format: .jpeg, quality: 80)
    var isDeveloping = false
    var folder = DevelopFolder(base: URL(fileURLWithPath: "/tmp/develop-fields", isDirectory: true), usesSubfolder: true, rollName: "2026-12-01")
}

private struct Fields: View {
    @Bindable var draft: Draft

    var body: some View {
        VStack {
            DevelopFolderField(choice: $draft.folder) { _ in }
            QualityControl(output: $draft.output)
        }
        .disabled(draft.isDeveloping)
        .frame(width: 320)
    }
}

/// What the Develop settings' fields show is what a develop uses, however the value came in.
@MainActor @Suite(.serialized)
struct DevelopFieldEntryTests {
    private static func fields(in view: NSView) -> [NSTextField] {
        ((view as? NSTextField).map { $0.isEditable ? [$0] : [] } ?? []) + view.subviews.flatMap { fields(in: $0) }
    }

    private func withFields(_ locale: String = "en_US", _ body: @MainActor (Draft, NSWindow, _ name: NSTextField, _ quality: NSTextField) async throws -> Void) async throws {
        let draft = Draft()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: Fields(draft: draft).environment(\.locale, Locale(identifier: locale)))
        window.makeKeyAndOrderFront(nil)
        try await settle(window)
        let fields = Self.fields(in: try #require(window.contentView))
        try #require(fields.count == 2)
        try await body(draft, window, fields[0], fields[1])
    }

    private func settle(_ window: NSWindow) async throws {
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
    }

    private func type(_ text: String, in field: NSTextField, _ window: NSWindow) throws {
        window.makeFirstResponder(field)
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        for character in text { editor.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0)) }
    }

    @Test func aValueSetThroughAccessibilityIsTheOneUsed() async throws {
        try await withFields { draft, window, name, quality in
            name.cell?.setAccessibilityValue("Instagram 2026-12-01")
            quality.cell?.setAccessibilityValue("100")
            #expect(draft.folder.subfolderName == "Instagram 2026-12-01")
            #expect(draft.output.quality == 100)
            try await settle(window)
            #expect(name.stringValue == "Instagram 2026-12-01")
            #expect(quality.stringValue == "100")
        }
    }

    @Test func qualityTakesTheDigitsOfItsLanguageAndPlainOnes() async throws {
        try await withFields("ar_EG") { draft, window, _, quality in
            #expect(quality.stringValue == "٨٠")
            try type("٩٥", in: quality, window)
            #expect(draft.output.quality == 95)
            try type("70", in: quality, window)
            #expect(draft.output.quality == 70)
            for (text, expected) in [("85abc", 70), ("1,000", 70), ("9 0", 70), ("60.5", 70), ("٦٠x", 70), ("٦٠", 60)] {
                quality.cell?.setAccessibilityValue(text)
                #expect(draft.output.quality == expected, "\(text)")
            }
        }
    }

    @Test func aValueAccessibilityCannotSetRevertsOnScreen() async throws {
        try await withFields { draft, window, _, quality in
            for (text, expected) in [("150", 100), ("fine", 100), ("", 100), ("-4", 0)] {
                quality.cell?.setAccessibilityValue(text)
                try await settle(window)
                #expect(draft.output.quality == expected)
                #expect(quality.stringValue == String(expected))
            }
        }
    }

    @Test func typingNeedsNoReturn() async throws {
        try await withFields { draft, window, name, quality in
            try type("Instagram", in: name, window)
            #expect(draft.folder.subfolderName == "Instagram")
            try type("95", in: quality, window)
            #expect(draft.output.quality == 95)
            try await settle(window)
            #expect(name.stringValue == "Instagram")
            #expect(quality.stringValue == "95")
        }
    }

    @Test func aTypedNumberOutOfRangeSettlesWhenTheFieldLetsGo() async throws {
        try await withFields { draft, window, _, quality in
            try type("150", in: quality, window)
            try await settle(window)
            #expect(quality.stringValue == "150")
            #expect(draft.output.quality == 100)
            window.makeFirstResponder(nil)
            #expect(quality.stringValue == "100")
        }
    }

    @Test(arguments: [("150", 100), ("", 80)])
    func aFieldLeftInTheMiddleOfAnEntryShowsWhatTheDevelopUses(typed: String, used: Int) async throws {
        try await withFields { draft, window, _, quality in
            window.makeFirstResponder(quality)
            let editor = try #require(quality.currentEditor() as? NSTextView)
            editor.selectAll(nil)
            editor.insertText(typed, replacementRange: NSRange(location: NSNotFound, length: 0))
            #expect(quality.stringValue == typed)
            for developing in [true, false] {
                draft.isDeveloping = developing
                try await settle(window)
                #expect(quality.stringValue == String(used) && draft.output.quality == used)
                #expect(quality.currentEditor() == nil)
            }
        }
    }

    @Test func aChangeElsewhereShowsInTheField() async throws {
        try await withFields { draft, window, name, quality in
            draft.output.quality = 61
            draft.folder.subfolderName = "Elsewhere"
            try await settle(window)
            #expect(quality.stringValue == "61")
            #expect(name.stringValue == "Elsewhere")
        }
    }
}

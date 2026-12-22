import AppKit
import Testing
@testable import ArgentApp

@MainActor
struct FilePanelMenuTests {
    @Test func aFilePanelWithTheKeyboardKeepsItsOwnShortcuts() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model()
            await model.open(fixture.roll)
            #expect(model.menuState.actsOnRoll && !model.menuState.isInterrupted)

            model.followKeyWindow(NSOpenPanel())
            #expect(model.menuState.isInterrupted && !model.menuState.actsOnRoll && !model.menuState.actsOnFrames)

            model.followKeyWindow(NSWindow())
            #expect(model.menuState.actsOnRoll && !model.menuState.isInterrupted)
        }
    }

    private final class Sheet: NSWindow {
        var panel: NSWindow?
        override var sheetParent: NSWindow? { panel }
    }

    @Test func aSheetOnAFilePanelIsStillThePanels() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), sheet = Sheet()
            sheet.panel = NSOpenPanel()
            model.followKeyWindow(sheet)
            #expect(model.isFilePanelKey)
            sheet.panel = NSWindow()
            model.followKeyWindow(sheet)
            #expect(!model.isFilePanelKey)
        }
    }

    @Test func theWindowFollowsAPanelThatTakesTheKeyboard() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model()
            await model.open(fixture.roll)
            let (window, _) = ContextMenuTests.window(ContentView().environment(model), size: CGSize(width: 1280, height: 860))
            defer { window.close() }
            let panel = NSOpenPanel()
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: panel)
            #expect(model.isFilePanelKey)
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: panel)
            #expect(!model.isFilePanelKey)
        }
    }
}

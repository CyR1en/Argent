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
}

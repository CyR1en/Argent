import AppKit
@testable import ArgentApp
import ArgentRoll
import SwiftUI
import Testing

@MainActor struct InstagramPresetTests {
    @Test func everyPresetFitsItsRowInTheDevelopPanel() {
        _ = NSApplication.shared
        #expect(InstagramPresets.shapes.map(\.size) == OutputSettings.Size.instagramPresets)
        let room = Graphite.Metric.inspectorPanelWidth - 2 * Graphite.Metric.inspectorPadding - DevelopOutputRows.labelWidth
        for output in [OutputSettings()] + OutputSettings.Size.instagramPresets.map(OutputSettings().applyingInstagramPreset) {
            let view = NSHostingView(rootView: InstagramPresets(output: .constant(output)).fixedSize())
            view.layoutSubtreeIfNeeded()
            #expect(view.fittingSize.width > 0 && view.fittingSize.width <= room, "\(output.size.title) takes \(view.fittingSize.width) of \(room)")
        }
    }
}

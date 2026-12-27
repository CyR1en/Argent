import AppKit
import SwiftUI
import Testing
@testable import ArgentApp

@MainActor @Suite(.serialized)
struct GraphiteSegmentedTests {
    @MainActor @Observable fileprivate final class Choices {
        var selected: Int? = 0
        var canOpenFrame = false
        var isEnabled = true
        var count = 2
    }

    private struct PickerFixture: View {
        @Bindable var choices: Choices
        let tabs: Bool

        var body: some View {
            GraphiteSegmented(role: tabs ? .tabs : .valueSelection, selection: $choices.selected, segments: segments, fillsWidth: true)
                .frame(width: 248)
                .disabled(!choices.isEnabled)
        }

        var segments: [GraphiteSegmented<Int?>.Segment] {
            var segments: [GraphiteSegmented<Int?>.Segment] = [
                .init(value: 0, title: "Sheet", accessibilityLabel: "Contact sheet", symbol: "square.grid.2x2"),
                .init(value: 1, title: "Frame", help: "Open the selected frame.", isEnabled: choices.canOpenFrame,
                      symbol: "photo", showsTitleWithSymbol: true)
            ]
            if choices.count > 0 {
                segments.append(.init(value: 2, title: "All \(choices.count)", accessibilityLabel: "All, \(choices.count) frames"))
            }
            return segments
        }
    }

    private func control(in view: NSView) -> NSSegmentedControl? {
        if let control = view as? NSSegmentedControl { return control }
        for child in view.subviews {
            if let control = control(in: child) { return control }
        }
        return nil
    }

    private func options(_ control: NSSegmentedControl) -> [NSAccessibilityProtocol] {
        (control.cell?.accessibilityChildren() ?? []).compactMap { $0 as? NSAccessibilityProtocol }
    }

    @Test(arguments: [GraphiteButtonStyle.Size.small, .regular, .large])
    func pickersStandAsTallAsTheButtonsBesideThem(_ size: GraphiteButtonStyle.Size) {
        let host = NSHostingView(rootView: GraphiteSegmented(selection: .constant(0), segments: [
            .init(value: 0, title: "Fit"), .init(value: 1, title: "100%")
        ], size: size))
        #expect(host.fittingSize.height == GraphiteButtonStyle(size: size).height)
    }

    @Test func aPickerOfValuesIsInTheThemesColor() throws {
        let host = NSHostingView(rootView: GraphiteSegmented(selection: .constant(0), segments: [
            .init(value: 0, title: "Natural"), .init(value: 1, title: "Off")
        ]))
        host.layoutSubtreeIfNeeded()
        let bezel = try #require(control(in: host)?.selectedSegmentBezelColor?.usingColorSpace(.sRGB))
        let tint = try #require(NSColor(Graphite.controlTint).usingColorSpace(.sRGB))
        #expect(abs(bezel.redComponent - tint.redComponent) < 0.01)
        #expect(abs(bezel.greenComponent - tint.greenComponent) < 0.01)
        #expect(abs(bezel.blueComponent - tint.blueComponent) < 0.01)
    }

    @Test func tabsExposeTheirLabelsAndEnableIndividualDestinations() throws {
        let choices = Choices()
        let (window, host) = ContextMenuTests.window(PickerFixture(choices: choices, tabs: true))
        defer { window.close() }
        let picker = try #require(control(in: host))
        #expect(picker.role == .tabs)
        #expect(picker.cell?.accessibilityRole() == .tabGroup)
        #expect(picker.borderShape == .capsule)
        #expect(picker.frame.width == 248)
        #expect(picker.selectedSegment == 0)
        #expect(picker.image(forSegment: 0) != nil)
        #expect(picker.label(forSegment: 0) == "")
        #expect(picker.image(forSegment: 1) != nil)
        #expect(picker.label(forSegment: 1) == "Frame")
        #expect(picker.toolTip(forSegment: 1) == "Open the selected frame.")
        #expect(!picker.isEnabled(forSegment: 1))
        #expect(options(picker).first?.accessibilityLabel() == "Contact sheet")
        let disabled = try #require(options(picker).dropFirst().first)
        #expect(!disabled.isAccessibilityEnabled())

        choices.canOpenFrame = true
        ContextMenuTests.settle(host)
        #expect(picker.isEnabled(forSegment: 1))
        let frame = try #require(options(picker).dropFirst().first)
        #expect(frame.isAccessibilityEnabled())
        // A synthesized accessibility press can terminate the next hosted-window test in SwiftPM.
        let action = try #require(picker.action)
        picker.selectedSegment = 1
        #expect(picker.sendAction(action, to: picker.target))
        ContextMenuTests.settle(host)
        #expect(choices.selected == 1)
        #expect(picker.selectedSegment == 1)
        choices.selected = 0
        ContextMenuTests.settle(host)
        #expect(picker.selectedSegment == 0)
    }

    @Test func keepingNightlyRestoresTheSelectionAndAllowsRetryingStable() throws {
        let suite = "camera.argent.Argent.tests.channelPicker.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let updates = UpdateController(defaults: defaults, bundleChannel: "nightly")
        updates.notePendingQuitUpdate(.init(buildVersion: "1200", version: "0.2.0 nightly", isNightly: true))
        updates.confirmChannelSwitchWithPendingNightly = { _ in false }
        let channel = Binding(get: { updates.channel }, set: { updates.setChannel($0) })
        let (window, host) = ContextMenuTests.window(GraphiteSegmented(selection: channel, segments: [
            .init(value: .stable, title: "Stable"), .init(value: .nightly, title: "Nightly")
        ]))
        defer { window.close() }
        let picker = try #require(control(in: host))
        let action = try #require(picker.action)
        #expect(picker.selectedSegment == 1)

        picker.selectedSegment = 0
        #expect(picker.sendAction(action, to: picker.target))
        ContextMenuTests.settle(host)
        #expect(updates.channel == .nightly)
        #expect(picker.selectedSegment == 1)

        updates.confirmChannelSwitchWithPendingNightly = { _ in true }
        picker.selectedSegment = 0
        #expect(picker.sendAction(action, to: picker.target))
        ContextMenuTests.settle(host)
        #expect(updates.channel == .stable)
        #expect(picker.selectedSegment == 0)
    }

    @Test func valuesAllowNoSelectionAndFollowTheEnabledState() throws {
        let choices = Choices()
        choices.selected = nil
        let (window, host) = ContextMenuTests.window(PickerFixture(choices: choices, tabs: false))
        defer { window.close() }
        let picker = try #require(control(in: host))
        #expect(picker.role == .valueSelection)
        #expect(picker.cell?.accessibilityRole() == .radioGroup)
        #expect(picker.selectedSegment == -1)
        choices.isEnabled = false
        ContextMenuTests.settle(host)
        #expect(!picker.isEnabled)
        choices.isEnabled = true
        choices.selected = 2
        ContextMenuTests.settle(host)
        #expect(picker.isEnabled)
        #expect(!picker.isEnabled(forSegment: 1))
        #expect(picker.selectedSegment == 2)
        choices.selected = 99
        ContextMenuTests.settle(host)
        #expect(picker.selectedSegment == -1)
        #expect(choices.selected == 99)
    }

    @Test func countAndDestinationChangesUpdateAnExistingControl() throws {
        let choices = Choices()
        choices.selected = 2
        let (window, host) = ContextMenuTests.window(PickerFixture(choices: choices, tabs: true))
        defer { window.close() }
        let picker = try #require(control(in: host))
        choices.count = 42
        ContextMenuTests.settle(host)
        #expect(picker.label(forSegment: 2) == "All 42")
        #expect(options(picker).last?.accessibilityLabel() == "All, 42 frames")
        choices.count = 0
        ContextMenuTests.settle(host)
        #expect(picker.segmentCount == 2)
        #expect(picker.selectedSegment == -1)
        #expect(choices.selected == 2)
        choices.count = 5
        ContextMenuTests.settle(host)
        #expect(picker.segmentCount == 3)
        #expect(picker.selectedSegment == 2)
        #expect(options(picker).last?.accessibilityLabel() == "All, 5 frames")
    }
}

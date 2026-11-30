import AppKit
import ArgentCore
import SwiftUI
import Testing
@testable import ArgentApp

@MainActor @Suite(.serialized) struct CurveGraphNumberCommitTests {
    @Test func addingAPointKeepsTheJustCommittedOutput() async throws {
        let curve = try await clickAfterNumberCommit(input: 96, output: 95)
        #expect(curve.points.map(\.input) == [0, 64, 96, 128, 192, 255])
        #expect(curve.points.first { $0.input == 96 }?.output == 95)
        #expect(curve.points.first { $0.input == 64 }?.output == 100)
    }

    @Test func clickingNearTheJustMovedPointKeepsThePointCount() async throws {
        // Eight graph units from the committed handle, within its hit radius but outside the same-input tolerance.
        let curve = try await clickAfterNumberCommit(input: 72, output: 100)
        #expect(curve.points.map(\.input) == [0, 64, 128, 192, 255])
        #expect(curve.points.first { $0.input == 64 }?.output == 100)
    }

    private func clickAfterNumberCommit(input: Int, output: Int) async throws -> ChannelCurve {
        let preset = ToneCurves.Preset.softContrast.curve
        var points = preset.points
        points[1] = try CurvePoint(input: 64, output: 100)
        let committed = try preset.setting(points: points)
        var curve = preset, selectedPoint = 1

        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 0, width: 265, height: 265)
        let window = EventWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: CurveGraph(
            curve: Binding(get: { curve }, set: { curve = $0 }),
            selectedPoint: Binding(get: { selectedPoint }, set: { selectedPoint = $0 }),
            channel: .constant(.tone), version: ToneCurves.currentVersion, pointMode: true, histogram: [],
            takeFocusRequest: nil, onEditingChanged: { editing in
                // The number field commits to the binding before SwiftUI updates the native graph.
                if editing { curve = committed }
            }).frame(width: frame.width, height: frame.height))
        window.contentView = host
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if graph(in: host)?.curve == preset { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let graph = try #require(graph(in: host))
        try #require(graph.curve == preset)
        let plot = graph.bounds.insetBy(dx: 5, dy: 5)
        let location = graph.convert(NSPoint(x: plot.minX + CGFloat(input) / 255 * plot.width,
                                             y: plot.maxY - CGFloat(output) / 255 * plot.height), to: nil)
        window.queue(.leftMouseUp) { _ in location }
        graph.mouseDown(with: window.event(.leftMouseDown, at: location))
        return curve
    }

    private func graph(in view: NSView) -> CurveGraphView? {
        (view as? CurveGraphView) ?? view.subviews.lazy.compactMap { graph(in: $0) }.first
    }
}

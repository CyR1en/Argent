import AppKit
import SwiftUI
import Testing
@testable import ArgentApp

@MainActor @Suite(.serialized) struct HeldDropTests {
    private static let size = HeldMotion.Size(resting: CGSize(width: 11, height: 11), held: CGSize(width: 24, height: 18))
    private static let refresh: TimeInterval = 1.0 / 120

    private func shape(_ motion: HeldMotion) -> CGRect { motion.rect(around: .zero, size: Self.size) }

    /// One refresh of the motion at its own speed, whatever `ARGENT_MOTION_SLOW` says.
    private func step(_ motion: inout HeldMotion) { motion.advance(by: Self.refresh * Graphite.Motion.slow) }

    private func settle(_ motion: inout HeldMotion) -> TimeInterval {
        var time: TimeInterval = 0
        while !motion.isSettled, time < 5 {
            step(&motion)
            time += Self.refresh
        }
        return time
    }

    private func settle(_ lens: SliderLens) {
        for _ in 0..<5000 where !lens.motion.isSettled { lens.advance(by: 1.0 / 30) }
    }

    private func held() -> HeldMotion {
        var motion = HeldMotion()
        motion.level = 1
        _ = settle(&motion)
        return motion
    }

    private func expect(_ shape: CGRect, is size: CGSize, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(abs(shape.width - size.width) < 0.1 && abs(shape.height - size.height) < 0.1 && abs(shape.midX) < 0.1,
                "\(shape)", sourceLocation: sourceLocation)
    }

    @Test func aKnobSwellsInTheHandAndComesBackToItsOwnSize() {
        var motion = HeldMotion()
        #expect(motion.isSettled)
        expect(shape(motion), is: Self.size.resting)
        motion.level = 1
        #expect(!motion.isSettled)
        #expect(settle(&motion) < 0.6)
        expect(shape(motion), is: Self.size.held)
        motion.level = 0
        #expect(settle(&motion) < 0.8)
        expect(shape(motion), is: Self.size.resting)
    }

    @Test(arguments: [CGFloat(1), -1])
    func theEdgeAheadStaysWithTheHandAndTheOneBehindCatchesUp(way: CGFloat) {
        var motion = held()
        motion.move(by: way * 12)
        let moving = shape(motion), half = Self.size.held.width / 2
        let ahead = way > 0 ? moving.maxX : -moving.minX, behind = way > 0 ? -moving.minX : moving.maxX
        #expect(abs(ahead - half) < 0.1)
        #expect(behind > half + 4)
        #expect(moving.height < Self.size.held.height - 1)
        #expect(settle(&motion) < 0.8)
        expect(shape(motion), is: Self.size.held)
    }

    @Test(arguments: [CGFloat(1), -1])
    func aHandThatTurnsBackHasTheOtherEdgeWithItAtOnce(way: CGFloat) {
        var motion = held()
        motion.move(by: way * 24)
        step(&motion)
        motion.move(by: way * -24)
        let turned = shape(motion), half = Self.size.held.width / 2
        let ahead = way > 0 ? -turned.minX : turned.maxX, behind = way > 0 ? turned.maxX : -turned.minX
        #expect(abs(ahead - half) < 0.1)
        #expect(behind > half + 4)
        #expect(settle(&motion) < 0.8)
        expect(shape(motion), is: Self.size.held)
    }

    @Test func aPointerOverAKnobSwellsItButDoesNotClearIt() {
        var motion = HeldMotion(), most: CGFloat = 0, clearest: CGFloat = 0
        motion.level = HeldMotion.hovered
        while !motion.isSettled {
            step(&motion)
            most = max(most, motion.hold)
            clearest = max(clearest, motion.clarity)
        }
        #expect(most > HeldMotion.hovered && clearest == 0, "it springs past where it stops: \(most), \(clearest)")
        #expect(held().clarity > 0.99)
    }

    @Test func howeverFarItJumpsItKeepsToADropsShape() {
        var motion = held()
        for _ in 0..<20 { motion.move(by: 150) }
        #expect(shape(motion).width < Self.size.held.width + 9)
        #expect(shape(motion).height > Self.size.held.height * 0.75)
        #expect(settle(&motion) < 0.8)
    }

    private enum Setting: CaseIterable { case reduceMotion, reduceTransparency, increaseContrast }

    private struct Row {
        var spec = AdjustmentSliderSpec.light(.contrast)
        var showsEVScale = false
        var isEnabled = true
        var setting: Setting?
        var width: CGFloat = 220
    }

    /// The slider as an inspector's row has it, in a window whose pointer is the test's. `body` also gets a way to change the row.
    private func withSlider(_ row: Row = Row(),
                            _ body: (EventWindow, AdjustmentSliderControl, @escaping @MainActor (Row) -> Void) throws -> Void) throws {
        _ = NSApplication.shared
        let window = EventWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var value: Float = 0
        let binding = Binding(get: { value }, set: { value = $0 })
        @MainActor func view(_ row: Row) -> some View {
            AdjustmentSlider(value: binding, spec: row.spec, onEditingChanged: { _ in }, onReset: {}, onFocusChanged: { _ in },
                             showsEVScale: row.showsEVScale)
                .frame(width: row.width)
                .disabled(!row.isEnabled)
                .environment(\._accessibilityReduceMotion, row.setting == .reduceMotion)
                .environment(\._accessibilityReduceTransparency, row.setting == .reduceTransparency)
                .environment(\._colorSchemeContrast, row.setting == .increaseContrast ? .increased : .standard)
        }
        let host = NSHostingView(rootView: view(row))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func found(_ view: NSView) -> AdjustmentSliderControl? {
            (view as? AdjustmentSliderControl) ?? view.subviews.lazy.compactMap(found).first
        }
        try body(window, try #require(found(host))) { row in
            host.rootView = view(row)
            host.layoutSubtreeIfNeeded()
        }
    }

    private func press(_ slider: AdjustmentSliderControl, in window: EventWindow, dragging distance: CGFloat = 0,
                       _ held: @escaping @MainActor () -> Void) {
        let start = slider.convert(NSPoint(x: slider.knob.midX, y: slider.knob.midY), to: nil)
        window.queue(.leftMouseDragged) { _ in NSPoint(x: start.x + distance, y: start.y) }
        window.queue(.leftMouseUp) { window in
            held()
            return window.location
        }
        slider.mouseDown(with: window.event(.leftMouseDown, at: start))
    }

    @Test func aHeldKnobIsClearGlassUntilItIsAtRestAgain() throws {
        try withSlider { window, slider, _ in
            #expect(slider.lens == nil)
            var held: (style: NSGlassEffectView.Style, frame: CGRect, knob: CGRect, opacity: CGFloat)?
            press(slider, in: window, dragging: 30) {
                guard let lens = slider.lens else { return }
                settle(lens)
                held = (lens.style, lens.frame, slider.knob, lens.alphaValue)
            }
            let shown = try #require(held)
            #expect(shown.style == .clear && shown.opacity == 1)
            #expect(abs(shown.frame.midX - shown.knob.midX) < 0.1 && abs(shown.frame.width - 24) < 0.1)
            #expect(slider.doubleValue > 0)
            let lens = try #require(slider.lens)
            #expect(lens.motion.level == 0)
            settle(lens)
            #expect(slider.lens == nil && lens.superview == nil && slider.subviews.isEmpty)
        }
    }

    @Test func theLensLeavesThePointerAndVoiceOverToTheSlider() throws {
        try withSlider(Row(spec: .light(.exposure), showsEVScale: true)) { window, slider, _ in
            var under: NSView?, hidden: [Bool] = []
            press(slider, in: window) {
                under = slider.hitTest(slider.convert(NSPoint(x: slider.knob.midX, y: slider.knob.midY), to: slider.superview))
                hidden = slider.subviews.map { $0.isAccessibilityHidden() && !$0.isAccessibilityElement() }
            }
            #expect(under === slider)
            #expect(hidden == [true, true], "the glass, and the scale on it")
        }
    }

    @Test func theExposureScaleIsDrawnOnTheLensThatCoversIt() throws {
        try withSlider(Row(spec: .light(.exposure), showsEVScale: true)) { window, slider, _ in
            var drawn: (inked: Set<Int>, middle: CGFloat, scale: CGFloat)?
            press(slider, in: window) {
                guard let lens = slider.lens, let scale = slider.subviews.last, scale !== lens else { return }
                settle(lens)
                guard let bitmap = scale.bitmapImageRepForCachingDisplay(in: scale.bounds) else { return }
                scale.cacheDisplay(in: scale.bounds, to: bitmap)
                let inked = (0..<bitmap.pixelsWide).filter { (bitmap.colorAt(x: $0, y: bitmap.pixelsHigh / 2)?.alphaComponent ?? 0) > 0.1 }
                drawn = (Set(inked), slider.knob.midX - scale.frame.minX, CGFloat(bitmap.pixelsWide) / scale.bounds.width)
            }
            let shown = try #require(drawn), third = (slider.bounds.width - 2 * AdjustmentSliderControl.trackInset) / 30
            func isInked(_ x: CGFloat) -> Bool { shown.inked.contains(Int((x * shown.scale).rounded(.down))) }
            #expect(isInked(shown.middle), "the needle")
            #expect(isInked(shown.middle - third) && isInked(shown.middle + third), "a third of a stop to either side")
            #expect(!isInked(shown.middle - third / 2) && !isInked(shown.middle + third / 2))
        }
    }

    @Test(arguments: Setting.allCases)
    private func aKnobKeepsItsOwnLookUnderTheAccessibilitySettings(setting: Setting) throws {
        try withSlider(Row(setting: setting)) { window, slider, _ in
            var hadLens = false
            press(slider, in: window, dragging: 20) { hadLens = slider.lens != nil }
            #expect(!hadLens && slider.lens == nil && slider.doubleValue > 0)
        }
    }

    private enum Change: CaseIterable {
        case reduceMotion, reduceTransparency, increaseContrast, disabled, exposureScale

        func made(to row: Row) -> Row {
            var row = row
            switch self {
            case .reduceMotion: row.setting = .reduceMotion
            case .reduceTransparency: row.setting = .reduceTransparency
            case .increaseContrast: row.setting = .increaseContrast
            case .disabled: row.isEnabled = false
            case .exposureScale: row.showsEVScale = true
            }
            return row
        }
    }

    @Test(arguments: Change.allCases)
    private func aChangeThatLeavesAHeldKnobNoLensPutsItAwayAtOnce(change: Change) throws {
        let row = Row(spec: .light(.exposure))
        try withSlider(row) { window, slider, show in
            var before = false, after = true
            press(slider, in: window, dragging: 20) {
                before = slider.lens != nil
                show(change.made(to: row))
                after = slider.lens != nil || !slider.subviews.isEmpty
            }
            #expect(before && !after && slider.lens == nil)
        }
    }

    @Test(arguments: [false, true])
    func theLensStaysOnAKnobThatMovesWithItsTrack(showsEVScale: Bool) throws {
        let row = Row(spec: .light(.exposure), showsEVScale: showsEVScale)
        try withSlider(row) { window, slider, show in
            var shapes: [(lens: CGRect, knob: CGRect)] = []
            press(slider, in: window, dragging: 40) {
                guard let lens = slider.lens else { return }
                settle(lens)
                shapes.append((lens.frame, slider.knob))
                for changed in [Row(spec: row.spec, showsEVScale: showsEVScale, width: 150),
                                Row(spec: .light(.contrast), showsEVScale: showsEVScale, width: 150)] {
                    show(changed)
                    shapes.append((lens.frame, slider.knob))
                }
                #expect(slider.lens === lens)
            }
            #expect(shapes.count == 3 && Set(shapes.map(\.knob.midX)).count == 3, "\(shapes)")
            for shape in shapes {
                #expect(abs(shape.lens.midX - shape.knob.midX) < 0.1 && abs(shape.lens.width - shapes[0].lens.width) < 0.1, "\(shape)")
            }
        }
    }

    @Test func reduceMotionTurnedOnWhileAKnobIsHeldPutsItAtRestAtOnce() async throws {
        _ = NSApplication.shared
        @MainActor final class Seen { var holds: [CGFloat] = [] }
        let seen = Seen()
        @MainActor func view(still: Bool) -> some View {
            HeldDrop(x: 0, level: 1, size: Self.size) { _, motion in
                let _ = seen.holds.append(motion.hold)
                Color.clear
            }
            .environment(\._accessibilityReduceMotion, still)
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 60, height: 40), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: view(still: false))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let deadline = Date().addingTimeInterval(5)
        while (seen.holds.last ?? 0) < 0.1, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require((seen.holds.last ?? 0) >= 0.1)
        host.rootView = view(still: true)
        host.layoutSubtreeIfNeeded()
        #expect(seen.holds.last == 0)
    }

    @Test func theStraightenDialHasNoLens() throws {
        try withSlider(Row(spec: .geometry(.straighten))) { window, slider, _ in
            var hadLens = false
            press(slider, in: window, dragging: 20) { hadLens = slider.lens != nil }
            #expect(!hadLens && slider.lens == nil && slider.doubleValue != 0)
        }
    }

    @Test func aSliderTakenFromItsWindowTakesItsLensWithIt() throws {
        try withSlider { window, slider, _ in
            press(slider, in: window) {}
            #expect(slider.lens != nil)
            slider.removeFromSuperview()
            #expect(slider.lens == nil && slider.subviews.isEmpty)
        }
    }
}

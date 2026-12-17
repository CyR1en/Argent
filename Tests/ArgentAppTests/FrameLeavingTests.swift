import AppKit
import SwiftUI
import Testing
@testable import ArgentApp

/// The frame view on its way back to the sheet, in an attached workspace: how long it stays in the window once the frame
/// is closed, and what a click, a key and a scroll of the sheet find meanwhile. SwiftUI keeps a view that leaves on a
/// transition, drawn and taking clicks, until its animation has ended, and its own spring ends long after the frame
/// view has stopped moving (`RestingSpring`).
@MainActor @Suite(.serialized) struct FrameLeavingTests {
    private func withWorkspace(_ body: @MainActor (RollModel, NSView) async throws -> Void) async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            for index in AutoDecisionStateTests.names.count..<24 {
                let raw = fixture.roll.appendingPathComponent("Extra-\(index).ARW")
                try writeSequenceHeader(raw, captured: AutoDecisionStateTests.captured(index), tail: Data(UUID().uuidString.utf8))
            }
            let model = fixture.model()
            await model.open(fixture.roll)
            let wasShown = model.isAdjustmentsShown
            model.isAdjustmentsShown = false
            defer { model.isAdjustmentsShown = wasShown }
            let (window, host) = ContextMenuTests.window(ContentView().environment(model), size: CGSize(width: 1512, height: 950))
            defer { window.close() }
            model.changeSize(by: 1)
            model.changeSize(by: 1)
            model.selection = 7
            try await Task.sleep(for: .milliseconds(600))
            try await body(model, host)
        }
    }

    private func views<T: NSView>(_ type: T.Type, in root: NSView) -> [T] {
        ((root as? T).map { [$0] } ?? []) + root.subviews.flatMap { views(type, in: $0) }
    }

    private func sheetScroller(_ host: NSView) throws -> NSScrollView {
        let found = views(NSScrollView.self, in: host).first { $0.documentView is SheetCollectionView }
        return try #require(found)
    }

    private func hasFrameView(_ host: NSView) -> Bool { !views(MaskCanvasView.self, in: host).isEmpty }

    private func poll(atMost seconds: TimeInterval, until done: () -> Bool) async throws -> Bool {
        var waited = 0.0, last = CACurrentMediaTime()
        while !done() {
            guard waited < seconds else { return false }
            try await Task.sleep(for: .milliseconds(10))
            let now = CACurrentMediaTime()
            waited += min(now - last, 0.05)
            last = now
        }
        return true
    }

    private func wait(for shown: Bool, in host: NSView, atMost seconds: TimeInterval) async throws -> TimeInterval? {
        let start = CACurrentMediaTime()
        guard try await poll(atMost: seconds, until: { hasFrameView(host) == shown }) else { return nil }
        return CACurrentMediaTime() - start
    }

    private func secondsToLeave(_ model: RollModel, _ host: NSView, closedAfter open: Duration, within limit: TimeInterval) async throws -> TimeInterval {
        var least = TimeInterval.infinity
        for _ in 0..<3 where least >= limit {
            model.openFrame()
            try #require(try await wait(for: true, in: host, atMost: 2) != nil)
            try await Task.sleep(for: open)
            model.closeFrame()
            least = min(least, try #require(try await wait(for: false, in: host, atMost: 6)))
        }
        return least
    }

    @Test func theFrameViewLeavesOnASpringThatEndsAtRestToTheEye() {
        #expect(Graphite.Motion.hero.base is RestingSpring)
    }

    @Test func theSpringInAWindowGoesAndEndsAsItsArithmeticSays() async throws {
        let hero = try #require(Graphite.Motion.hero.base as? RestingSpring)
        let spring = Spring(response: hero.response, dampingRatio: hero.dampingFraction)
        for _ in 0..<3 {
            let record = WitnessedSpring.Record(), moved = Moved()
            let (window, _) = ContextMenuTests.window(Moves(moved: moved, animation: Animation(WitnessedSpring(spring: hero, record: record))))
            defer { window.close() }
            record.turn = { Task { @MainActor in moved.x = 0 } }
            moved.x = 300
            _ = try await poll(atMost: 6) { record.ended != nil }
            let ended = try #require(record.ended)
            guard let merge = record.merges.first else { continue }
            #expect(record.merges.count == 1)
            #expect(merge.time >= WitnessedSpring.Record.turnsAt)
            let out = SpringLeg<Double>(), back = SpringLeg(target: 300.0).redirected(at: merge.time, from: 300, spring: spring)
            let given = record.given
            try #require(merge.asked > 0 && merge.asked < given.count)
            #expect(abs(given[merge.asked].value - back.state(at: merge.time, to: 0, spring: spring).position) < 300 * 6 * (given[merge.asked].time - merge.time) + 1e-6)
            for (index, asked) in given.enumerated() {
                let leg = index < merge.asked ? out : back, target = index < merge.asked ? 300.0 : 0
                let now = leg.state(at: asked.time, to: target, spring: spring)
                #expect(abs(asked.value - now.position) < 1e-6)
                #expect(!now.isAtRest)
            }
            #expect(back.state(at: ended, to: 0, spring: spring).isAtRest)
            return
        }
        Issue.record("The spring had ended before it could be sent back, three times")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["ARGENT_MEASURE"] == "1"))
    func aClosedFrameHasLeftTheWindowOnceItHasLanded() async throws {
        try await withWorkspace { model, host in
            guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            #expect(model.sheetGrid?.wellInWindow(of: 7) != nil)
            let settled = try await secondsToLeave(model, host, closedAfter: .milliseconds(1500), within: 1)
            let turnedBack = try await secondsToLeave(model, host, closedAfter: .milliseconds(400), within: 1)
            print(String(format: "frame view left the window %.2f s after a settled close, %.2f s after one turned back", settled, turnedBack))
            #expect(settled < 1)
            #expect(turnedBack < 1)
        }
    }

    private func sheetClosedOnto(_ model: RollModel, _ host: NSView,
                                 placed: @MainActor (NSScrollView) async throws -> Void = { _ in }) async throws -> NSScrollView? {
        for _ in 0..<3 {
            let first = try sheetScroller(host)
            try await placed(first)
            model.openFrame()
            try #require(try await wait(for: true, in: host, atMost: 2) != nil)
            try await Task.sleep(for: .milliseconds(200))
            model.closeFrame()
            try #require(try await wait(for: false, in: host, atMost: 6) != nil)
            try await Task.sleep(for: .milliseconds(300))
            if try sheetScroller(host) === first { return first }
        }
        return nil
    }

    @Test func aSheetStillThereWhenTheFrameIsClosedGoesToTheFrame() async throws {
        try await withWorkspace { model, host in
            guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            let frame = 15
            model.selection = frame
            let count = try #require(model.roll?.frames.count)
            var onTheFrame = CGFloat.zero
            let reused = try await sheetClosedOnto(model, host) { sheet in
                let clip = sheet.contentView
                let geometry = SheetGeometry(width: clip.bounds.width, targetCell: Metrics.thumbnailWidths[model.sizeStep])
                clip.setBoundsOrigin(NSPoint(x: 0, y: geometry.frame(ofItem: frame).minY - ContactSheet.Spacing.topFade))
                sheet.reflectScrolledClipView(clip)
                try await Task.sleep(for: .milliseconds(300))
                onTheFrame = geometry.offset(revealing: frame, count: count, current: clip.bounds.minY, viewport: clip.bounds.height,
                                             centered: true)
                try #require(abs(clip.bounds.minY - onTheFrame) > 50)
            }
            let sheet = try #require(reused, "The sheet the frame was opened from had gone before the frame was closed, three times")
            #expect(abs(sheet.contentView.bounds.minY - onTheFrame) < 1)
        }
    }

    @Test func aSheetStillThereWhenTheFrameIsClosedTakesTheKeys() async throws {
        try await withWorkspace { model, host in
            guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            let reused = try await sheetClosedOnto(model, host)
            _ = try #require(reused, "The sheet the frame was opened from had gone before the frame was closed, three times")
            let window = try #require(host.window), before = model.selection
            try press(NSDownArrowFunctionKey, code: 125, in: window)
            #expect(model.selection != before)
        }
    }

    @Test func aFrameOnItsWayOutLeavesClicksToTheSheet() async throws {
        try await withWorkspace { model, host in
            guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            let sheetTookIt = try await clickedOnTheWayOut(model, host)
            #expect(sheetTookIt)
        }
    }

    @Test func aFrameViewStillThereWhenTheFrameIsOpenedAgainTakesTheKeys() async throws {
        try await withWorkspace { model, host in
            guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            let window = try #require(host.window)
            var reused = false
            for _ in 0..<3 where !reused {
                model.openFrame()
                try #require(try await wait(for: true, in: host, atMost: 2) != nil)
                try await Task.sleep(for: .milliseconds(1200))
                let first = try #require(views(MaskCanvasView.self, in: host).first)
                model.closeFrame()
                try await Task.sleep(for: .milliseconds(200))
                model.openFrame()
                try await Task.sleep(for: .milliseconds(1200))
                reused = views(MaskCanvasView.self, in: host).first === first
                if reused {
                    #expect(!model.isComparing)
                    try press(0x20, code: 49, modifiers: [], in: window)
                    #expect(model.isComparing)
                    try press(0x20, code: 49, modifiers: [], up: true, in: window)
                    #expect(!model.isComparing)
                }
                model.closeFrame()
                try #require(try await wait(for: false, in: host, atMost: 6) != nil)
            }
            #expect(reused, "The frame view had left the window before the frame was opened again, three times")
        }
    }

    private func frameViewOpacity(_ host: NSView) -> CGFloat {
        guard let canvas = views(MaskCanvasView.self, in: host).first else { return 0 }
        return sequence(first: canvas as NSView, next: { $0.superview }).reduce(1) { $0 * $1.alphaValue }
    }

    private func press(_ character: Int, code: UInt16, modifiers: NSEvent.ModifierFlags = [.numericPad, .function], up: Bool = false,
                       in window: NSWindow) throws {
        let characters = String(Character(UnicodeScalar(UInt16(character))!))
        let key = try #require(NSEvent.keyEvent(with: up ? .keyUp : .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        window.sendEvent(key)
    }

    /// Waited for, not timed (`poll`): the sheet scrolled by the keys moves on an animation whose first step comes after
    /// the model has heard of the scroll, 12 ms on an idle Mac and more than the 50 ms this once waited on a busy one, and
    /// SwiftUI draws the frame view clear in a later turn than a wheel's scroll moves the sheet in.
    private func opacityOnceScrolled(_ model: RollModel, _ host: NSView, scroll: @MainActor (NSScrollView) throws -> Void) async throws -> CGFloat? {
        for _ in 0..<3 {
            model.openFrame()
            try #require(try await wait(for: true, in: host, atMost: 2) != nil)
            try await Task.sleep(for: .milliseconds(1200))
            model.closeFrame()
            try await Task.sleep(for: .milliseconds(100))
            let before = frameViewOpacity(host)
            let sheet = try sheetScroller(host), from = sheet.contentView.bounds.minY
            try scroll(sheet)
            var moved = false, after: CGFloat?
            _ = try await poll(atMost: 6) {
                moved = moved || sheet.contentView.bounds.minY != from
                let there = hasFrameView(host)
                if moved, there { after = frameViewOpacity(host) }
                return moved && (!there || after == 0)
            }
            #expect(moved, "The sheet did not move in six seconds of the test's own")
            try #require(try await wait(for: false, in: host, atMost: 6) != nil)
            if before == 1, let after { return after }
        }
        return nil
    }

    @Test func aFrameOnItsWayOutIsNotDrawnOverASheetScrolledFromUnderIt() async throws {
        try await withWorkspace { model, host in
            guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            let byHand = try await opacityOnceScrolled(model, host) { sheet in
                let notch = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -5, wheel2: 0, wheel3: 0))
                sheet.scrollWheel(with: try #require(NSEvent(cgEvent: notch)))
            }
            #expect(byHand == 0, "The frame view had left the window before the sheet could be scrolled, if nil")
            model.openFrame()
            try #require(try await wait(for: true, in: host, atMost: 2) != nil)
            try await Task.sleep(for: .milliseconds(100))
            #expect(frameViewOpacity(host) == 1)
            model.closeFrame()
            try #require(try await wait(for: false, in: host, atMost: 6) != nil)

            let window = try #require(host.window)
            let byKeys = try await opacityOnceScrolled(model, host) { _ in
                try press(NSEndFunctionKey, code: 119, in: window)
            }
            #expect(byKeys == 0, "The frame view had left the window before the sheet could be scrolled, if nil")
        }
    }

    private func clickedOnTheWayOut(_ model: RollModel, _ host: NSView) async throws -> Bool {
        for _ in 0..<3 {
            model.openFrame()
            try #require(try await wait(for: true, in: host, atMost: 2) != nil)
            try await Task.sleep(for: .milliseconds(1200))
            model.closeFrame()
            try await Task.sleep(for: .milliseconds(100))
            let sheet = try #require(views(SheetCollectionView.self, in: host).first)
            sheet.layoutSubtreeIfNeeded()
            let selection = try #require(model.selection)
            let cell = try #require(sheet.item(at: IndexPath(item: selection, section: 0))?.view)
            let point = cell.convert(NSPoint(x: cell.bounds.midX, y: cell.bounds.midY), to: nil)
            let under = host.hitTest(host.superview?.convert(point, from: nil) ?? point)
            let wasLeaving = hasFrameView(host)
            try #require(try await wait(for: false, in: host, atMost: 6) != nil)
            if wasLeaving { return sequence(first: under, next: { $0?.superview }).contains { $0 is SheetCollectionView } }
        }
        Issue.record("The frame view had left the window before a click could be tried, three times")
        return false
    }
}

private struct WitnessedSpring: CustomAnimation {
    final class Record: @unchecked Sendable {
        static let turnsAt: TimeInterval = 0.2
        var given: [(time: TimeInterval, value: Double)] = []
        var merges: [(time: TimeInterval, asked: Int)] = []
        var ended: TimeInterval?
        var turn: (@Sendable () -> Void)?
    }

    var spring: RestingSpring
    let record: Record

    static func == (one: WitnessedSpring, other: WitnessedSpring) -> Bool { one.spring == other.spring && one.record === other.record }
    func hash(into hasher: inout Hasher) { hasher.combine(spring) }

    func animate<V: VectorArithmetic>(value: V, time: TimeInterval, context: inout AnimationContext<V>) -> V? {
        let now = spring.animate(value: value, time: time, context: &context)
        if let now = now as? Double { record.given.append((time, now)) } else if now == nil { record.ended = time }
        if time >= Record.turnsAt, let turn = record.turn {
            record.turn = nil
            turn()
        }
        return now
    }

    func velocity<V: VectorArithmetic>(value: V, time: TimeInterval, context: AnimationContext<V>) -> V? {
        spring.velocity(value: value, time: time, context: context)
    }

    func shouldMerge<V: VectorArithmetic>(previous: Animation, value: V, time: TimeInterval, context: inout AnimationContext<V>) -> Bool {
        guard let previous = previous.base as? WitnessedSpring else { return false }
        record.merges.append((time, record.given.count))
        return spring.shouldMerge(previous: Animation(previous.spring), value: value, time: time, context: &context)
    }
}

@MainActor @Observable private final class Moved {
    var x = 0.0
}

private struct Moves: View {
    let moved: Moved
    let animation: Animation

    var body: some View {
        Color.clear.frame(width: 10, height: 10).modifier(Slid(x: moved.x)).animation(animation, value: moved.x)
    }
}

private struct Slid: ViewModifier, @preconcurrency Animatable {
    var x: Double
    var animatableData: Double {
        get { x }
        set { x = newValue }
    }

    func body(content: Content) -> some View { content.offset(x: x / 100) }
}

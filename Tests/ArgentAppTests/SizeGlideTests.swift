import AppKit
import ArgentRoll
import CoreGraphics
import SwiftUI
import Testing
@testable import ArgentApp

@MainActor @Suite(.serialized) struct SizeGlideTests {
    nonisolated static var glidesShow: Bool {
        let locked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
        return CGDisplayIsAsleep(CGMainDisplayID()) == 0 && !locked && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private static func withSheet(selecting selected: Int,
                                  _ body: (RollModel, NSWindow, NSView, NSCollectionView) throws -> Void) async throws {
        try await FlagStateTests.withRoll { fixture in
            for index in 8..<72 {
                try writeSequenceHeader(fixture.roll.appendingPathComponent(String(format: "DSC1%03d.ARW", index)),
                                        captured: String(format: "2026:10:21 11:%02d:%02d", index / 60, index % 60),
                                        tail: Data(UUID().uuidString.utf8))
            }
            let model = FlagStateTests.model(fixture), gate = MeasurementGate()
            let frames = try await FlagStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            #expect(frames.count == 72)
            model.selection = frames[selected].id
            let (window, host, collection) = try FrameMenuTests.sheet(model, size: NSSize(width: 1100, height: 760))
            defer { window.close() }
            ContextMenuTests.settle(host)
            #expect(misfits(collection) == [])
            try body(model, window, host, collection)
        }
    }

    private static func run(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private static func contents(of path: IndexPath, in collection: NSCollectionView) -> (cell: NSView, hosted: NSView)? {
        guard let cell = collection.item(at: path)?.view as? HostedCellView, let hosted = cell.hosted else { return nil }
        return (cell, hosted)
    }

    private static func misfits(_ collection: NSCollectionView) -> [String] {
        let paths = collection.indexPathsForVisibleItems().sorted()
        guard !paths.isEmpty else { return ["no cell in view"] }
        return paths.compactMap { path in
            guard let found = contents(of: path, in: collection) else { return "cell \(path.item) has no item with a hosting view" }
            return found.hosted.frame == found.cell.bounds ? nil
                : "cell \(path.item) is \(found.cell.bounds.size), its contents \(found.hosted.frame)"
        }
    }

    private static func isGliding(_ collection: NSCollectionView) -> Bool {
        collection.indexPathsForVisibleItems().contains { path in
            contents(of: path, in: collection).map { $0.hosted.frame != $0.cell.bounds } ?? false
        }
    }

    private static func land(_ collection: NSCollectionView) {
        run(SheetGridController.sizeGlide + 0.2)
        for _ in 0..<60 where !misfits(collection).isEmpty { run(0.05) }
    }

    @discardableResult
    private static func send(_ steps: [Int], every gap: TimeInterval = 0.03, to model: RollModel, in collection: NSCollectionView) -> Int {
        var overlapping = 0
        for step in steps {
            if isGliding(collection) { overlapping += 1 }
            model.changeSize(by: step)
            run(gap)
        }
        land(collection)
        return overlapping
    }

    @Test(.enabled(if: glidesShow, "a glide is stepped at the display's refreshes: none with it asleep or locked, or with Reduce Motion"))
    func sizesSentFasterThanTheyAreGlidedToLeaveEachCellsContentsOnTheirCell() async throws {
        try await Self.withSheet(selecting: 36) { model, _, _, collection in
            let start = model.sizeStep
            let before = FrameMenuTests.frame(ofCell: 0, in: collection).width
            model.changeSize(by: 1)
            for _ in 0..<100 where FrameMenuTests.frame(ofCell: 0, in: collection).width == before { Self.run(0.01) }
            #expect(FrameMenuTests.frame(ofCell: 0, in: collection).width != before)
            Self.land(collection)
            try #require(Self.misfits(collection) == [], "a single glide left cells' contents off their cell")

            #expect(Self.send([1, -1, -1, -1], to: model, in: collection) >= 1)
            #expect(model.sizeStep == 0)
            #expect(Self.misfits(collection) == [])

            #expect(Self.send([1, 1, 1], to: model, in: collection) >= 1)
            #expect(model.sizeStep == Metrics.thumbnailWidths.count - 1)
            #expect(Self.misfits(collection) == [])
            #expect(Self.send([-1, -1, 1, -1, -1, 1, 1, -1], to: model, in: collection) >= 1)
            #expect(Self.misfits(collection) == [])

            var midway = 0
            for _ in 0..<3 where midway == 0 {
                model.changeSize(by: 1)
                let sent = Date()
                for _ in 0..<100 where !Self.isGliding(collection) || Date().timeIntervalSince(sent) < SheetGridController.sizeGlide / 3 {
                    Self.run(0.01)
                }
                midway = Self.send([-1], to: model, in: collection)
            }
            #expect(midway == 1)
            #expect(model.sizeStep == start)
            #expect(Self.misfits(collection) == [])
        }
    }

    @Test func aCellResizedPutsItsContentsOnItselfWhateverSizeTheyWereCaughtAt() async throws {
        try await Self.withSheet(selecting: 0) { _, window, host, collection in
            let paths = collection.indexPathsForVisibleItems()
            #expect(!paths.isEmpty)
            for path in paths {
                let contents = try #require(Self.contents(of: path, in: collection)).hosted
                contents.setFrameSize(NSSize(width: contents.frame.width + 31, height: contents.frame.height + 20.5))
            }
            #expect(Self.misfits(collection).count == paths.count)

            let before = FrameMenuTests.frame(ofCell: 0, in: collection).size
            window.setContentSize(NSSize(width: 900, height: 760))
            for _ in 0..<40 where FrameMenuTests.frame(ofCell: 0, in: collection).size == before { ContextMenuTests.settle(host, turns: 1) }
            ContextMenuTests.settle(host)
            #expect(FrameMenuTests.frame(ofCell: 0, in: collection).size != before)
            let after = collection.indexPathsForVisibleItems()
            #expect(!paths.intersection(after).isEmpty)
            for path in after {
                #expect(collection.item(at: path)?.view.frame == FrameMenuTests.frame(ofCell: path.item, in: collection))
            }
            #expect(Self.misfits(collection) == [])
        }
    }

    @Test func anImportCellsContentsFollowItsSize() throws {
        let item = ImportItem()
        item.view.setFrameSize(NSSize(width: 160, height: 200))
        let inputs = ImportCellInputs(frame: ImportFrame(id: "DCIM/100MSDCF/DSC00001.ARW", frame: nil), badge: nil, isKept: true,
                                      isChanged: false, leftPlace: "on the card", width: 160, isSelected: false)
        item.show(inputs, loader: ThumbnailLoader(), toggle: {}, press: {}, select: {})
        let cell = try #require(item.view as? HostedCellView)
        let contents = try #require(cell.hosted)
        #expect(contents.superview === cell)
        #expect(contents.frame == cell.bounds)

        contents.setFrameSize(NSSize(width: contents.frame.width + 31, height: contents.frame.height + 20.5))
        cell.setFrameSize(NSSize(width: 120, height: 150))
        #expect(contents.frame == NSRect(x: 0, y: 0, width: 120, height: 150))

        contents.setFrameSize(NSSize(width: 64, height: 48))
        item.prepareForReuse()
        #expect(contents.frame == cell.bounds)
    }

    @Test func aCellsOtherViewsResizeByTheirOwnMask() {
        let cell = HostedCellView(frame: NSRect(x: 0, y: 0, width: 160, height: 200))
        let hosted = NSView(), badge = NSView(frame: NSRect(x: 10, y: 10, width: 20, height: 20))
        badge.autoresizingMask = [.width]
        cell.host(hosted)
        cell.addSubview(badge)
        hosted.setFrameSize(NSSize(width: 60, height: 60))
        cell.setFrameSize(NSSize(width: 200, height: 100))
        #expect(hosted.frame == NSRect(x: 0, y: 0, width: 200, height: 100))
        #expect(badge.frame == NSRect(x: 10, y: 10, width: 60, height: 20))
    }
}

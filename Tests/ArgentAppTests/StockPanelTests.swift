import ArgentCore
import ArgentRoll
import CoreGraphics
import SwiftUI
import Testing
@testable import ArgentApp

/// Scope and menu wording, plus the shelf's layout, paging and selection visibility.
@MainActor @Suite struct StockPanelTests {
    @Test func openingOrScrollingUnderAStationaryPointerDoesNotPreview() {
        let hover = StockShelfHover()
        let start = CGPoint(x: 40, y: 20)
        hover.reset(at: start)
        hover.point(at: "first", location: start)
        #expect(hover.stockID == nil)

        let moved = CGPoint(x: 42, y: 20)
        hover.point(at: "first", location: moved)
        #expect(hover.stockID == "first")
        // A keyboard selection moves the shelf beneath the same pointer.
        hover.reset(at: moved)
        hover.point(at: "next", location: moved)
        #expect(hover.stockID == nil)
        hover.point(at: "next", location: CGPoint(x: 43, y: 20))
        hover.leave("first")
        #expect(hover.stockID == "next")
    }

    @Test func crossingBetweenSamplesKeepsTheLastPreviewUntilTheNextOneIsReady() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            try AutoDecisionStateTests.writeToyStock("second", in: fixture.stocks)
            try AutoDecisionStateTests.writeToyStock("third", in: fixture.stocks)
            let model = fixture.model()
            await model.open(fixture.roll)
            model.toggleStockPanel()
            let original = model.stockIndex
            let others = model.installedStocks.indices.filter { $0 != original }
            try #require(others.count == 2)
            let first = model.installedStocks[others[0]].id
            let second = model.installedStocks[others[1]].id
            let hover = StockShelfHover()
            hover.point(at: first, location: CGPoint(x: 5, y: 5))
            await hover.previewWhenSettled(in: model)
            #expect(model.stockPreview == StockPreview(index: others[0], source: .pointer))
            hover.leave(first)
            hover.point(at: second, location: CGPoint(x: 105, y: 5))
            #expect(model.stockPreview?.index == others[0])
            await hover.previewWhenSettled(in: model)
            #expect(model.stockPreview == StockPreview(index: others[1], source: .pointer))
            hover.leave(second)
            await hover.previewWhenSettled(in: model)
            #expect(model.stockPreview == nil && model.stockIndex == original)
        }
    }

    @Test func menusUseTheStockForTheirOwnScope() {
        var state = MenuState()
        #expect(!state.canSetFrameLabBalance)
        state.openFrame = Frame(id: 0, url: URL(fileURLWithPath: "/tmp/frame.ARW"), info: ARWFrameInfo())
        state.rollUsesOnlyMonochrome = true
        #expect(!state.canSetRollLabBalance && state.canSetFrameLabBalance)
        state.rollUsesOnlyMonochrome = false
        state.frameUsesMonochrome = true
        #expect(state.canSetRollLabBalance && !state.canSetFrameLabBalance)
    }

    @Test func monochromeRollWithAColorOverrideStillOffersLabBalance() throws {
        let silver = try #require(MonochromeFilm.stocks.first)
        let color = Stock(id: "color", displayName: "Color", status: "synthetic",
                          boxSpeed: 400, densityRange: 1, negative: .identity(), print: .identity())
        let folder = URL(fileURLWithPath: "/roll", isDirectory: true)
        let frames = (0..<2).map { Frame(id: $0, url: folder.appendingPathComponent("\($0).ARW"), info: ARWFrameInfo()) }
        let roll = Roll(folder: folder, frames: frames)
        var state = MenuState(hasRoll: true, openFrame: frames[0], frameUsesMonochrome: true)
        state.rollUsesOnlyMonochrome = RollModel.usesOnlyMonochrome(roll, defaultStock: silver) { _ in silver }
        #expect(!state.canSetRollLabBalance)
        state.rollUsesOnlyMonochrome = RollModel.usesOnlyMonochrome(roll, defaultStock: silver) {
            $0 == frames[1] ? color : silver
        }
        #expect(state.canSetRollLabBalance && !state.canSetFrameLabBalance)
    }

    @Test func eachLineSaysWhatItSets() {
        #expect(ControlsScope.roll.title == "Whole roll")
        #expect(ControlsScope.frame.title == "This frame")
        #expect(ControlsScope(frame: nil) == .roll)
        // VoiceOver hears whether a frame's value is its own; the roll's values need no such word.
        #expect(RollControlsView.ownership(.frame, isOwn: true) == ", this frame only")
        #expect(RollControlsView.ownership(.frame, isOwn: false) == ", same as roll")
        #expect(RollControlsView.ownership(.roll, isOwn: true) == "")
    }

    @Test func ratedAtShowsTheSpeedOnItsFaceAndInWordsInItsItems() {
        #expect(RollControlsView.ratedAtFace(.boxSpeed, boxSpeed: 400) == "400")
        #expect(RollControlsView.ratedAtFace(.oneStopUnder, boxSpeed: 400) == "800")
        #expect(RollControlsView.ratedAtFace(.oneStopOver, boxSpeed: 400) == "200")
        // No grouping separator: 1600, not 1,600.
        #expect(RollControlsView.ratedAtFace(.twoStopsUnder, boxSpeed: 400) == "1600")
        #expect(RollControlsView.ratedAtFace(.oneStopUnder, boxSpeed: 0) == "One stop under")
        #expect(RollControlsView.ratedAtItem(.oneStopUnder, boxSpeed: 400) == "800, one stop under")
        #expect(RollControlsView.sameAsRollItem(RollControlsView.ratedAtItem(.boxSpeed, boxSpeed: 400))
                == "Same as roll, 400, box speed")
        #expect(RollControlsView.sameAsRollItem(RollControls.LabBalance.auto.title) == "Same as roll, Auto")
    }

    @Test func theStockInUseIsDescribedInASentence() {
        #expect(StockCharacter.sentence(for: "kodak-portra-400") == "Warm neutral skin, soft highlight roll-off")
        #expect(StockCharacter.line(for: "kodak-portra-400") == "warm neutral skin, soft highlight roll-off")
        #expect(StockCharacter.sentence(for: "unknown-stock") == nil)
        #expect(StockCharacter.sentence(for: nil) == nil)
        #expect(StockCharacter.sentence(forStock: nil) == nil)

        let custom = Stock(id: "custom", displayName: "Custom", status: "synthetic",
                           boxSpeed: 400, densityRange: 1, negative: .identity(), print: .identity(),
                           characterLine: "warm amber tones")
        #expect(StockCharacter.sentence(forStock: custom) == "Warm amber tones")
    }

    @Test func theStockChooserSharesItsNumberKeysWithTheMenu() {
        #expect(StockChooserButton.key(for: 0) == KeyboardShortcut(KeyEquivalent("1"), modifiers: []))
        #expect(StockChooserButton.key(for: 5) == KeyboardShortcut(KeyEquivalent("6"), modifiers: []))
        #expect(StockChooserButton.key(for: 9) == nil)
        #expect(StockChooserButton.help(stockCount: 6)
                == "The film stock for the whole roll: every frame without its own develops through it. Keys 1 to 6.")
        #expect(StockChooserButton.help(stockCount: 12).hasSuffix("Keys 1 to 9."))
        #expect(StockChooserButton.help(stockCount: 0) == "The film stock for the whole roll: every frame without its own develops through it.")
        // In the frame view it is the open frame's.
        #expect(StockChooserButton.help(stockCount: 6, isFrame: true, isOwn: true, roll: "Portra 400")
                == "This frame's own film stock. The roll's is Portra 400. Keys 1 to 6.")
        #expect(StockChooserButton.help(stockCount: 0, isFrame: true)
                == "This frame's film stock, the same as the roll's. Choosing another gives the frame its own.")
    }

    @Test func sixShallowSamplesFitAWideShelfAndBrowseInANarrowOne() {
        let wide = StockShelfLayout(width: 1076, count: 6)
        #expect(!wide.showsPaging)
        #expect(wide.contentWidth <= wide.viewportWidth)
        #expect(wide.viewportWidth - wide.contentWidth < 6)
        #expect(StockShelfLayout.pictureHeight < StockShelfLayout.minimumSampleWidth / 2)
        #expect(StockShelfLayout.sampleHeight < 80)

        let narrow = StockShelfLayout(width: 346, count: 6)
        #expect(narrow.showsPaging)
        #expect(narrow.sampleWidth == StockShelfLayout.minimumSampleWidth)
        #expect(narrow.viewportWidth + 2 * (StockShelfLayout.pagingWidth + StockShelfLayout.pagingGap) == 346)
        #expect(narrow.contentWidth > narrow.viewportWidth)
    }

    @Test func palettePagesFiveWholeStocksWithoutClippingEitherEnd() {
        let layout = StockShelfLayout(width: 570 - 2 * 8, count: 14)
        let pitch = layout.sampleWidth + StockShelfLayout.gap
        let occupied = 5 * pitch - StockShelfLayout.gap
        #expect(occupied <= layout.viewportWidth)
        #expect(layout.viewportWidth - occupied < StockShelfLayout.gap)
        #expect(layout.pageOffset(forward: true, from: 0) == 5 * pitch)
        #expect(layout.offset(revealing: 4, from: 0) == 0)
        #expect(layout.offset(revealing: 5, from: 0) + layout.viewportWidth == 6 * pitch - StockShelfLayout.gap)
    }

    @Test func pagingCanReachBothEnds() {
        for width: CGFloat in [240, 346, 600] {
            let layout = StockShelfLayout(width: width, count: 6)
            var offset: CGFloat = 0
            var pages = 0
            while offset < layout.maximumOffset, pages < 6 {
                let next = layout.pageOffset(forward: true, from: offset)
                #expect(next > offset)
                #expect(next <= layout.maximumOffset)
                offset = next
                pages += 1
            }
            #expect(offset == layout.maximumOffset)
            #expect(layout.pageOffset(forward: true, from: offset) == offset)
            while offset > 0, pages < 12 {
                let previous = layout.pageOffset(forward: false, from: offset)
                #expect(previous < offset)
                offset = previous
                pages += 1
            }
            #expect(offset == 0)
            #expect(layout.pageOffset(forward: false, from: offset) == 0)
        }
    }

    @Test func everyKeyboardSelectionStaysVisibleAcrossResizing() {
        for selected in 0..<6 {
            var offset: CGFloat = 0
            // Wider, narrower, then wider again; cover the point where paging buttons appear.
            for width: CGFloat in [1076, 346, 680, 677, 240, 900, 346] {
                let layout = StockShelfLayout(width: width, count: 6)
                offset = layout.offset(revealing: selected, from: offset)
                let leading = CGFloat(selected) * (layout.sampleWidth + StockShelfLayout.gap)
                #expect(offset >= 0 && offset <= layout.maximumOffset)
                #expect(leading >= offset)
                #expect(leading + layout.sampleWidth <= offset + layout.viewportWidth)
                // An already visible selection preserves the user's browsing position.
                #expect(layout.offset(revealing: selected, from: offset) == offset)
            }
        }
        let narrow = StockShelfLayout(width: 346, count: 6)
        #expect(narrow.offset(revealing: 0, from: narrow.maximumOffset) == 0)
        #expect(narrow.offset(revealing: 5, from: 0) == narrow.maximumOffset)
    }

    @Test func halationBarMapsPointerCoordinatesAcrossTheRange() {
        #expect(HalationControl.value(at: -20, width: 228) == 0)
        #expect(HalationControl.value(at: 0, width: 228) == 0)
        #expect(HalationControl.value(at: 114, width: 228) == 100)
        #expect(HalationControl.value(at: 228, width: 228) == 200)
        #expect(HalationControl.value(at: 300, width: 228) == 200)
        #expect(HalationControl.value(at: 50, width: 0) == OutputSettings.defaultHalation)
        // Readout scrub moves relative to its starting value and clamps to 0...200.
        #expect(HalationControl.scrubbed(from: 100, steps: -4) == 96)
        #expect(HalationControl.scrubbed(from: 100, steps: 25) == 125)
        #expect(HalationControl.scrubbed(from: 10, steps: -40) == 0)
        #expect(HalationControl.scrubbed(from: 190, steps: 40) == 200)
        // Overshooting a limit with Shift does not stick when reversing without Shift, and preserves fractional motion.
        let overshootHigh = HalationControl.advanceScrub(steps: 0, delta: 12, from: 190, largeStep: true)
        #expect(overshootHigh.value == 200 && overshootHigh.steps == 10)
        let reverseHigh = HalationControl.advanceScrub(steps: overshootHigh.steps, delta: -20, from: 190, largeStep: false)
        #expect(reverseHigh.value == 180 && reverseHigh.steps == -10)
        let overshootLow = HalationControl.advanceScrub(steps: 0, delta: -12, from: 10, largeStep: true)
        #expect(overshootLow.value == 0 && overshootLow.steps == -10)
        let reverseLow = HalationControl.advanceScrub(steps: overshootLow.steps, delta: 5, from: 10, largeStep: false)
        #expect(reverseLow.value == 5 && reverseLow.steps == -5)
        let fine1 = HalationControl.advanceScrub(steps: 0, delta: 0.6, from: 0, largeStep: false)
        let fine2 = HalationControl.advanceScrub(steps: fine1.steps, delta: 0.6, from: 0, largeStep: false)
        #expect(fine1.value == 0 && fine2.value == 1)
    }

    @Test func emptyAndTinyShelvesHaveFiniteScrollTargets() {
        let empty = StockShelfLayout(width: 346, count: 0)
        #expect(!empty.showsPaging && empty.contentWidth == 0 && empty.maximumOffset == 0)
        #expect(empty.offset(revealing: 0, from: 100) == 0)
        #expect(empty.pageOffset(forward: true, from: 0) == 0)
        for width: CGFloat in [0, 40, 90] {
            let layout = StockShelfLayout(width: width, count: 6)
            #expect(layout.viewportWidth >= 0 && layout.sampleWidth >= StockShelfLayout.minimumSampleWidth)
            for index in 0..<6 {
                let offset = layout.offset(revealing: index, from: 0)
                #expect(offset.isFinite && offset >= 0 && offset <= layout.maximumOffset)
            }
        }
    }
}

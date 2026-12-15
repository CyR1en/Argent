import Testing
@testable import ArgentApp

@Suite struct LibraryArtworkTests {
    @Test func stripLabelsReferToTheSampledFramesInTheCache() {
        let samples = LibrarySample.strip(count: 10, frames: 104, slots: 6)
        #expect(samples.map(\.index) == [0, 2, 4, 5, 7, 9])
        #expect(samples.map(\.edge) == ["01", "24", "47", "58", "81", "104"])
    }

    @Test func incompleteAndUnknownRollsShowPreviewPositions() {
        let samples = LibrarySample.strip(count: 8, frames: 104, slots: 4)
        #expect(samples.map(\.edge) == ["P01", "P03", "P06", "P08"])
        #expect(LibrarySample.strip(count: 2, frames: nil, slots: 6).map(\.edge) == ["P01", "P02"])
    }

    @Test func sparseRollsLeaveUnusedSlotsBlank() {
        #expect(LibrarySample.strip(count: 0, frames: 14, slots: 4).isEmpty)
        #expect(LibrarySample.strip(count: 2, frames: 2, slots: 6).map(\.edge) == ["01", "02"])
        #expect(LibrarySample.mosaic(count: 0, selected: 4).isEmpty)
        #expect(LibrarySample.mosaic(count: 1, selected: nil) == [0])
        #expect(LibrarySample.mosaic(count: 2, selected: 1) == [1, 0])
    }

    @Test func scrubbingAndKeyboardSelectionRotateTheMosaic() {
        let selected = LibrarySample.scrub(x: 310, width: 360, count: 6)
        #expect(selected == 5)
        #expect(LibrarySample.mosaic(count: 6, selected: selected) == [5, 1, 3])
        #expect(LibrarySample.mosaic(count: 10, selected: nil) == [0, 3, 7])
        #expect(LibrarySample.mosaic(count: 10, selected: 8) == [8, 1, 5])
        #expect(LibrarySample.mosaic(count: 3, selected: 5) == [0, 1, 2])
        #expect(LibrarySample.scrub(x: 360, width: 360, count: 10) == 9)
        #expect(LibrarySample.scrub(x: -1, width: 360, count: 10) == 0)
        #expect(LibrarySample.scrub(x: 50, width: 360, count: 0) == nil)
    }
}

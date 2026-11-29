@testable import ArgentRoll
import Foundation
import Testing
@testable import ArgentApp

@Suite struct RollsPageMonthSectionTests {
    @Test(arguments: [false, true])
    func mixedDatesShareOneSectionPerMonth(oldestFirst: Bool) throws {
        let denver = try #require(TimeZone(identifier: "America/Denver"))
        let laterCapture = try roll("Later capture", at: "2026-11-01T08:00:00Z")
        let addedInNovember = try roll("Added in November", at: "2026-11-01T07:00:00Z", hasCapture: false)
        let addedInOctober = try roll("Added in October", at: "2026-11-01T05:00:00Z", hasCapture: false)
        let earlierCapture = try roll("Earlier capture", at: "2026-11-01T04:00:00Z")
        let september = try roll("September capture", at: "2026-09-01T00:00:00Z")
        let newestFirst = [laterCapture, addedInNovember, addedInOctober, earlierCapture, september]
        let rolls = oldestFirst ? Array(newestFirst.reversed()) : newestFirst

        let sections = RollMonth.grouping(rolls, oldestFirst: oldestFirst, localTimeZone: denver)

        let months = oldestFirst ? ["2026-9", "2026-10", "2026-11"] : ["2026-11", "2026-10", "2026-9"]
        try #require(sections.map(\.id) == months)
        let november = oldestFirst ? [earlierCapture, addedInNovember, laterCapture] : [laterCapture, addedInNovember, earlierCapture]
        let expectedRolls = oldestFirst ? [[september], [addedInOctober], november] : [november, [addedInOctober], [september]]
        #expect(sections.map(\.rolls) == expectedRolls)
    }

    private func roll(_ name: String, at timestamp: String, hasCapture: Bool = true) throws -> BookmarkStore.LibraryRoll {
        let date = try Date(timestamp, strategy: .iso8601)
        return BookmarkStore.LibraryRoll(id: UUID(), path: "/\(name)", name: name, bookmark: Data(), origin: .inPlace,
                                         source: nil, volume: nil, added: date, opened: nil,
                                         firstCapture: hasCapture ? date : nil, frameCount: nil)
    }
}

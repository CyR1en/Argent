import ArgentAgent
@testable import ArgentApp
import ArgentCore
import ArgentRoll
import ArgentTestSupport
import Foundation
import Testing

struct FixtureRollTests {
    @Test func scansEightHeadersAndLoadsTheToyStock() async throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let roll = await RollScanner.scan(fixture.roll)
        #expect(roll.unreadable.isEmpty)
        #expect(roll.frames.map(\.name) == ["DSC00008", "DSC00007", "DSC00006", "DSC00005",
                                           "DSC00004", "DSC00003", "DSC00002", "DSC00001"])
        #expect(roll.frames.allSatisfy { $0.info.captureDate != nil })
        let stock = try Stock.load(from: fixture.stocks.appendingPathComponent("toy"))
        #expect(stock.id == "toy")
    }

    @Test func scansTwoOccurrencesWithTheSameNameAndBytes() async throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let roll = await RollScanner.scan(fixture.duplicateNamesRoll)
        #expect(roll.unreadable.isEmpty)
        try #require(roll.frames.count == 2)
        #expect(roll.frames.map(\.name) == ["DSC00001", "DSC00001"])
        #expect(roll.frames.map(\.id) == [0, 1])
        #expect(roll.frames.map { $0.url.deletingLastPathComponent().lastPathComponent } == ["100MSDCF", "101MSDCF"])
        #expect(try Data(contentsOf: roll.frames[0].url) == Data(contentsOf: roll.frames[1].url))
    }

    @MainActor @Test func everyDescriptorHasOneHandler() {
        #expect(AgentToolHandler.all.map(\.name) == AgentCatalogue.all.map(\.name))
    }
}

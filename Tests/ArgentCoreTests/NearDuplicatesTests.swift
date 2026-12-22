import Foundation
import Testing
@testable import ArgentCore

@Suite struct NearDuplicatesTests {
    /// Prints here have one float, so their distance is its difference.
    private func frame(_ seconds: Double?, _ print: Float?, blur: Double? = 0.5, bracket: Int? = nil) -> NearDuplicates.Frame {
        NearDuplicates.Frame(captureDate: seconds.map(Date.init(timeIntervalSince1970:)), print: print.map { [$0] } ?? [], blur: blur, bracket: bracket)
    }

    private func sizes(_ frames: [NearDuplicates.Frame], atMost limit: Int = 48) -> [Int] {
        let groups = NearDuplicates.groups(frames, atMost: limit)
        #expect(groups.flatMap(\.members) == Array(frames.indices))
        return groups.map(\.members.count)
    }

    @Test func framesTakenAgainByHandMakeAGroup() {
        #expect(sizes([frame(0, 0), frame(4, 0.1), frame(63, 0.2), frame(124, 0.2), frame(125, 0.5), frame(126, 0.6)]) == [3, 1, 2])
        #expect(sizes([frame(0, 0), frame(nil, 0), frame(1, 0), frame(2, nil), frame(3, 0)]) == [1, 1, 1, 1, 1])
        #expect(sizes([]) == [])
    }

    @Test func aSlowChangeOfViewDoesNotChain() {
        #expect(sizes((0..<9).map { frame(Double($0), 0.1 * Float($0)) }) == [4, 4, 1])
        // Near to one before it, though not to the last.
        #expect(sizes([frame(0, 0), frame(1, -0.2), frame(2, 0.2)]) == [3])
    }

    @Test func aMissedFocusBetweenLikeFramesStaysWithThem() {
        #expect(sizes([frame(0, 0), frame(1, 0.8, blur: 9), frame(2, 0.9, blur: nil), frame(3, 0.1)]) == [4])
        #expect(sizes([frame(0, 0), frame(1, 0.8, blur: 9), frame(2, 0.8, blur: 9), frame(3, 0.8, blur: 9), frame(4, 0.1)]) == [1, 3, 1])
        // Sharp, so another subject; after the run, so nothing shows whose it is; too long before the next.
        #expect(sizes([frame(0, 0), frame(1, 0.8), frame(2, 0.1)]) == [1, 1, 1])
        #expect(sizes([frame(0, 0), frame(1, 0.8, blur: 9), frame(2, 0.4)]) == [1, 1, 1])
        #expect(sizes([frame(0, 0), frame(1, 0.8, blur: 9), frame(62, 0.1)]) == [1, 1, 1])
        #expect(sizes([frame(0, 0, blur: nil), frame(1, 0.8, blur: nil), frame(2, 0.1, blur: nil)]) == [1, 1, 1])
        #expect(sizes([frame(0, 0), frame(1, nil, blur: nil), frame(2, 0.1)]) == [1, 1, 1])
        // Its look does not bring in others like it.
        #expect(sizes([frame(0, 0), frame(1, 0.3, blur: 9), frame(2, 0), frame(3, 0.34)]) == [3, 1])
    }

    @Test func aBracketIsAGroupOfItsOwn() {
        #expect(sizes([frame(0, 0), frame(1, 0, bracket: 0), frame(1.1, 0.9, blur: nil, bracket: 0), frame(1.2, 0, bracket: 0),
                       frame(2, 0, bracket: 1), frame(2.1, 0, bracket: 1), frame(3, 0)]) == [1, 3, 2, 1])
        #expect(sizes([frame(0, 0), frame(1, 0.9, blur: 9, bracket: 0), frame(2, 0)]) == [1, 1, 1])
    }

    @Test func aFullGroupSaysThatItGoesOn() {
        let run = (0..<7).map { frame(Double($0), 0) }
        #expect(NearDuplicates.groups(run, atMost: 3) == [.init(members: 0..<3, isCut: true), .init(members: 3..<6, isCut: true), .init(members: 6..<7)])
        #expect(NearDuplicates.groups(Array(run.prefix(3)), atMost: 3) == [.init(members: 0..<3)])
        // A frame that missed focus is not left as the last without the one that shows whose it is.
        let missed = [frame(0, 0), frame(1, 0), frame(2, 0.8, blur: 9), frame(3, 0)]
        #expect(NearDuplicates.groups(missed, atMost: 3) == [.init(members: 0..<2, isCut: true), .init(members: 2..<3), .init(members: 3..<4)])
    }

    @Test func groupsFollowOnlyFromTheirFirstFrameAndAFewPastTheirLast() throws {
        // Two pictures by turns, with one to three missed frames now and then.
        let missed: Set<Int> = [2, 6, 7, 12, 13, 14, 20, 23, 24, 31]
        let made = (0..<36).map { frame(Double($0), missed.contains($0) ? 9 : Float($0 / 9 % 2), blur: missed.contains($0) ? 9 : 0.5) }
        for frames in [made, try Self.shoot()] {
            let whole = NearDuplicates.groups(frames, atMost: 48)
            #expect(whole.contains { $0.members.count > 4 })
            for group in whole {
                let end = min(frames.count, group.members.upperBound + NearDuplicates.lookAhead)
                let seen = NearDuplicates.groups(Array(frames[group.members.lowerBound..<end]), atMost: 48)
                #expect(seen[0].members.count == group.members.count)
            }
        }
        // One frame fewer would not do.
        let run = [frame(0, 0), frame(1, 9, blur: 9), frame(2, 9, blur: 9), frame(3, 0)]
        #expect(NearDuplicates.groups(run, atMost: 48)[0].members.count == 4)
        #expect(NearDuplicates.groups(Array(run.prefix(NearDuplicates.lookAhead)), atMost: 48)[0].members.count == 1)
    }

    @Test func aRealShootFallsIntoItsPictures() throws {
        let frames = try Self.shoot()
        let groups = NearDuplicates.groups(frames, atMost: 48).map(\.members)
        #expect(groups.count == 145 && groups.filter { $0.count == 1 }.count == 52)
        #expect(groups.map(\.count).max() == 36)
        // Neighbours a tenth of a second apart share a group far more often than not; those minutes apart never do.
        let pairs = zip(frames.indices, frames.indices.dropFirst())
        func share(_ gap: ClosedRange<Double>) -> Double {
            let near = pairs.filter { gap.contains(frames[$1].captureDate!.timeIntervalSince(frames[$0].captureDate!)) }
            return Double(near.filter { pair in groups.contains { $0.contains(pair.0) && $0.contains(pair.1) } }.count) / Double(near.count)
        }
        #expect(share(0...0.35) > 0.85 && share(61...100_000) == 0)
    }

    private static func shoot() throws -> [NearDuplicates.Frame] {
        try CullTests.shoot().sorted { ($0.captureDate!, $0.path) < ($1.captureDate!, $1.path) }
            .map { NearDuplicates.Frame(captureDate: $0.captureDate, print: $0.scores?.featurePrint ?? []) }
    }
}

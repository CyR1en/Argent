import Foundation
import Testing
@testable import ArgentCore

@Suite struct BracketFinderTests {
    static let start = Date(timeIntervalSince1970: 1_800_000_000)

    /// One frame's header: an a7 IV with a 24-70 at 35 mm and f/8, ISO 100 unless asked.
    static func header(at seconds: Double, shutter: Double?, iso: Int? = 100, aperture: Double? = 8, bias: Double? = nil,
                       model: String = "ILCE-7M4", lens: String = "FE 24-70mm F2.8 GM II", focal: Double? = 35) -> ARWFrameInfo {
        var lensMetadata = LensMetadata()
        lensMetadata.lensModel = lens
        lensMetadata.lensID = 32_876
        lensMetadata.lensSpecification = [24, 70, 2.8, 2.8]
        lensMetadata.focalLength = focal
        lensMetadata.fNumber = aperture
        return ARWFrameInfo(model: model, captureDate: start.addingTimeInterval(seconds), exposureTime: shutter, fNumber: aperture,
                            iso: iso, lensMetadata: lensMetadata, exposureBias: bias)
    }

    /// Frames at `stops` over a 1/125 s exposure, each starting `wait` seconds after the one before finished, as a
    /// camera's bracket drive takes them.
    static func run(_ stops: [Double], shutter base: Double = 1.0 / 125, wait: Double = 0.1, startingAt first: Double = 0,
                    biases: [Double?]? = nil) -> [ARWFrameInfo] {
        var seconds = first
        return stops.enumerated().map { index, stop in
            let shutter = base * pow(2, stop)
            defer { seconds += shutter + wait }
            return header(at: seconds, shutter: shutter, bias: biases?[index] ?? nil)
        }
    }

    /// A header the finder cannot read, at `seconds`: no exposure time.
    static func unreadable(at seconds: Double) -> ARWFrameInfo { header(at: seconds, shutter: nil) }

    struct Case: Sendable, CustomTestStringConvertible {
        var name: String
        var frames: [ARWFrameInfo]
        var brackets: [Range<Int>]
        var testDescription: String { name }
    }

    static let table: [Case] = {
        let three = run([-1, 0, 1])
        let afterThree = three.last!.captureDate!.timeIntervalSince(start) + three.last!.exposureTime!
        // Spans of two stops, so that no case hangs on whether a span of exactly one stop rounds to one.
        var lensChange = run([-2, 0, 2])
        lensChange[2].lensMetadata.focalLength = 50
        var bodyChange = run([-2, 0, 2])
        bodyChange[2].model = "ILCE-7RM5"
        var lensSwap = run([-2, 0, 2])
        lensSwap[2].lensMetadata.lensModel = "FE 35mm F1.4 GM"
        var backwards = run([-2, 0, 2])
        backwards[2].captureDate = backwards[0].captureDate!.addingTimeInterval(-1)
        return [
            Case(name: "a three", frames: three, brackets: [0..<3]),
            Case(name: "a five", frames: run([-2, -1, 0, 1, 2]), brackets: [0..<5]),
            Case(name: "a nine", frames: run([-4, -3, -2, -1, 0, 1, 2, 3, 4], wait: 0.05), brackets: [0..<9]),
            Case(name: "a two", frames: run([0, 1.3]), brackets: [0..<2]),
            Case(name: "a burst at one exposure", frames: run([0, 0, 0, 0, 0]), brackets: []),
            Case(name: "an aperture bracket", frames: [5.6, 8, 11].enumerated().map { index, aperture in
                header(at: Double(index) * 0.2, shutter: 1.0 / 125, aperture: aperture)
            }, brackets: []),
            Case(name: "an ISO bracket", frames: [100, 200, 400].enumerated().map { index, iso in
                header(at: Double(index) * 0.2, shutter: 1.0 / 125, iso: iso)
            }, brackets: [0..<3]),
            Case(name: "a gap too long", frames: run([-1, 1], wait: 2.1), brackets: []),
            Case(name: "a gap just short enough", frames: run([-1, 1], wait: 1.9), brackets: [0..<2]),
            // 2, 4 and 8 s: each starts 2.5 and 4.5 s after the one before, but half a second after it finished.
            Case(name: "a long exposure's gap", frames: run([-1, 0, 1], shutter: 4, wait: 0.5), brackets: [0..<3]),
            Case(name: "a long exposure with a long wait", frames: run([-1, 0, 1], shutter: 4, wait: 2.5), brackets: []),
            Case(name: "two brackets back to back, −0+", frames: run([-1, 0, 1, -1, 0, 1]), brackets: [0..<3, 3..<6]),
            Case(name: "two brackets back to back, 0−+", frames: run([0, -1, 1, 0, -1, 1]), brackets: [0..<3, 3..<6]),
            Case(name: "two brackets back to back, +0−", frames: run([1, 0, -1, 1, 0, -1]), brackets: [0..<3, 3..<6]),
            Case(name: "two fives back to back, 0−+", frames: run([0, -1, 1, -2, 2, 0, -1, 1, -2, 2]), brackets: [0..<5, 5..<10]),
            Case(name: "ten frames", frames: run([-4.5, -3.5, -2.5, -1.5, -0.5, 0.5, 1.5, 2.5, 3.5, 4.5], wait: 0.05), brackets: []),
            Case(name: "a missing header in the middle", frames: run([-2, 0]) + [unreadable(at: 0.4)] + run([2, 4], startingAt: 0.6),
                 brackets: [0..<2, 3..<5]),
            Case(name: "a missing header splits a three", frames: run([-2, 0]) + [unreadable(at: 0.4)] + run([2], startingAt: 0.6),
                 brackets: [0..<2]),
            Case(name: "an empty header in the middle", frames: run([-2, 0]) + [ARWFrameInfo()] + run([2, 4], startingAt: 0.6),
                 brackets: [0..<2, 3..<5]),
            Case(name: "no ISO", frames: [header(at: 0, shutter: 1.0 / 250, iso: nil), header(at: 0.1, shutter: 1.0 / 60, iso: nil)],
                 brackets: []),
            Case(name: "steps under the least step", frames: run([0, 0.15, 0.3, 0.45, 0.6, 0.75, 0.9]), brackets: []),
            Case(name: "a span under a stop", frames: run([-0.3, 0, 0.3]), brackets: []),
            Case(name: "a repeat a step away starts again", frames: run([0, 0.1, 1.5]), brackets: [1..<3]),
            Case(name: "a focal length change", frames: lensChange, brackets: [0..<2]),
            Case(name: "a body change", frames: bodyChange, brackets: [0..<2]),
            Case(name: "a lens change", frames: lensSwap, brackets: [0..<2]),
            Case(name: "a frame out of capture order", frames: backwards, brackets: [0..<2]),
            Case(name: "a three then another shot later", frames: three + run([-1, 0, 1], startingAt: afterThree + 5), brackets: [0..<3, 3..<6]),
            Case(name: "nothing", frames: [], brackets: []),
            Case(name: "one frame", frames: run([0]), brackets: []),
        ]
    }()

    @Test(arguments: table) func theHeaderRule(_ test: Case) {
        let found = BracketFinder.brackets(in: test.frames)
        #expect(found.map(\.members) == test.brackets)
        for bracket in found {
            #expect(bracket.stops.count == bracket.count)
            #expect(bracket.members.contains(bracket.base))
            #expect(bracket.stops[bracket.base - bracket.members.lowerBound] == 0)
        }
    }

    @Test func stopsAreEachMembersExposureOverTheBases() throws {
        let three = try #require(BracketFinder.brackets(in: Self.run([0, -2, 2])).first)
        #expect(three.base == 0)
        #expect(zip(three.stops, [0, -2, 2]).allSatisfy { abs($0 - $1) < 1e-9 })

        // ISO counts as exposure does: 1/125 s at ISO 400 holds what 1/250 s at ISO 800 holds, and twice 1/250 at 400.
        let iso = [Self.header(at: 0, shutter: 1.0 / 250, iso: 400), Self.header(at: 0.1, shutter: 1.0 / 125, iso: 400),
                   Self.header(at: 0.2, shutter: 1.0 / 125, iso: 800)]
        let found = try #require(BracketFinder.brackets(in: iso).first)
        #expect(found.base == 1)
        #expect(zip(found.stops, [-1, 0, 1]).allSatisfy { abs($0 - $1) < 1e-9 })
    }

    @Test func exposureIsShutterTimesISOOverTheApertureSquared() throws {
        let frame = Self.header(at: 0, shutter: 1.0 / 100, iso: 400, aperture: 2)
        #expect(abs(try #require(BracketFinder.exposure(frame)) - log2(0.01 * 400 / 4)) < 1e-12)
        #expect(BracketFinder.exposure(Self.header(at: 0, shutter: 0)) == nil)
        #expect(BracketFinder.exposure(Self.header(at: 0, shutter: 0.01, aperture: nil)) == nil)
        #expect(BracketFinder.exposure(ARWFrameInfo(exposureTime: 0.01, fNumber: 8, iso: 100)) == nil)
    }

    @Test func theBaseIsTheCompensationNearestZero() throws {
        // A bracket shot in A: the camera writes each member's compensation, 0 first.
        let zeroFirst = Self.run([0, -1, 1], biases: [0, -1, 1])
        #expect(try #require(BracketFinder.brackets(in: zeroFirst).first).base == 0)
        // The photographer dialled −0.3 and bracketed around it.
        let shifted = Self.run([-1, 0, 1], biases: [-1.3, -0.3, 0.7])
        #expect(try #require(BracketFinder.brackets(in: shifted).first).base == 1)
        // The base is found by compensation, not by exposure: it may sit at either end.
        let lopsided = Self.run([0, 1, 2], biases: [0, 1, 2])
        #expect(try #require(BracketFinder.brackets(in: lopsided).first).base == 0)
    }

    @Test func aTieOfCompensationTakesTheMiddleExposureOfTheTie() throws {
        // A bracket shot in M writes the same compensation on every member: the tie's middle is the median exposure,
        // whatever order the camera shot them in.
        let manual = Self.run([0, -1, 1], biases: [0, 0, 0])
        #expect(try #require(BracketFinder.brackets(in: manual).first).base == 0)
        let darkFirst = Self.run([-2, -1, 0, 1, 2], biases: [0.3, 0.3, 0.3, 0.3, 0.3])
        #expect(try #require(BracketFinder.brackets(in: darkFirst).first).base == 2)
        // Two equally near: the darker of the two.
        let even = Self.run([1, -1], biases: [1, -1])
        #expect(try #require(BracketFinder.brackets(in: even).first).base == 1)
    }

    @Test func withoutCompensationTheBaseIsTheMedianExposure() throws {
        #expect(try #require(BracketFinder.brackets(in: Self.run([0, -1, 1])).first).base == 0)
        #expect(try #require(BracketFinder.brackets(in: Self.run([-1, 0, 1])).first).base == 1)
        #expect(try #require(BracketFinder.brackets(in: Self.run([2, 1, 0, -1, -2])).first).base == 2)
        // An even count: the lower middle, the darker of the two.
        #expect(try #require(BracketFinder.brackets(in: Self.run([-1, 0, 1, 2])).first).base == 1)
        // A member without compensation leaves the compensation out of it.
        let partial = Self.run([-1, 0, 1], biases: [-1, nil, 1])
        #expect(try #require(BracketFinder.brackets(in: partial).first).base == 1)
    }

    @Test func aBaseIsCountedIntoTheInput() throws {
        let frames = Self.run([0, 0, -1, 1])
        let found = try #require(BracketFinder.brackets(in: frames).first)
        #expect(found.members == 1..<4)
        #expect(found.base == 1)
    }

    /// Headers hold nominal shutter times, so a third of a stop reads as little as 0.206 and a whole stop as little
    /// as 0.848. Both are still a bracket's.
    @Test func nominalShutterTimesStillMakeABracket() {
        func frames(_ shutters: [Double]) -> [ARWFrameInfo] {
            var seconds = 0.0
            return shutters.map { shutter in
                defer { seconds += shutter + 0.1 }
                return Self.header(at: seconds, shutter: shutter)
            }
        }
        // 1/15 to 1/8 s is one nominal stop and 0.907 measured.
        #expect(BracketFinder.brackets(in: frames([1.0 / 15, 1.0 / 8])).map(\.members) == [0..<2])
        // A third-stop five across 1/13 to 1/15 s, the shortest nominal third.
        #expect(BracketFinder.brackets(in: frames([1.0 / 25, 1.0 / 20, 1.0 / 15, 1.0 / 13, 1.0 / 10])).map(\.members) == [0..<5])
    }

    @Test func settingsMoveTheRule() {
        let five = Self.run([-2, -1, 0, 1, 2])
        #expect(BracketFinder.brackets(in: five, settings: .init(sizes: 2...3)).isEmpty)
        #expect(BracketFinder.brackets(in: five, settings: .init(minSpan: 5)).isEmpty)
        #expect(BracketFinder.brackets(in: Self.run([-1, 1], wait: 2.5), settings: .init(maxGap: 3)).map(\.members) == [0..<2])
        #expect(BracketFinder.brackets(in: Self.run([0, 0.25, 0.5, 0.75, 1.1])).map(\.members) == [0..<5])
        #expect(BracketFinder.brackets(in: Self.run([0, 0.25, 0.5, 0.75, 1.1]), settings: .init(minStep: 0.3)).isEmpty)
        #expect(BracketFinder.Settings() == .init(maxGap: 2, minStep: 0.2, minSpan: 0.8, sizes: 2...9))
    }
}

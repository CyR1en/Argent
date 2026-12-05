import Foundation
import Testing
@testable import ArgentCore

/// The cull with `keepsBracketsWhole`: a bracket's frames are all copied, and the switch off, or no bracket found,
/// gives today's verdicts to the last field.
@Suite struct CullBracketTests {
    /// A header at `stops` over 1/1000 s, f/8, ISO 100, from one body and lens. Its capture time is the input's.
    static func header(stops: Double, aperture: Double = 8) -> ARWFrameInfo {
        var lens = LensMetadata()
        lens.lensModel = "FE 24-70mm F2.8 GM II"
        lens.focalLength = 35
        return ARWFrameInfo(model: "ILCE-7M4", exposureTime: pow(2, stops) / 1000, fNumber: aperture, iso: 100, lensMetadata: lens)
    }

    static func frame(_ path: String, at seconds: TimeInterval, face: Double? = 0.5, aesthetics: Double = 0.5,
                      print: [Float] = [0, 0], stops: Double? = nil) -> CullInput {
        CullInput(path: path, captureDate: Date(timeIntervalSince1970: 1_800_000_000 + seconds),
                  scores: PreviewScores(faceQuality: face, aesthetics: aesthetics, featurePrint: print),
                  info: stops.map { header(stops: $0) })
    }

    /// The whole shoot of `CullTests`, each frame given a header whose exposure steps −1, 0, +1 through the shoot, so
    /// every run of frames shot moments apart reads as brackets.
    static func shootAsBrackets() throws -> [CullInput] {
        try CullTests.shoot().enumerated().map { index, frame in
            var frame = frame
            frame.info = header(stops: Double(index % 3) - 1)
            return frame
        }
    }

    /// The whole shoot, each frame given a header at one exposure: no bracket in it.
    static func shootAtOneExposure() throws -> [CullInput] {
        try CullTests.shoot().map { frame in
            var frame = frame
            frame.info = header(stops: 0)
            return frame
        }
    }

    static let off = CullSettings(keepsBracketsWhole: false)

    static let settings = CullTests.importChoices + [CullSettings(burstGap: 1), CullSettings(leavesEyesClosed: false)]

    @Test(arguments: settings) func withTheSwitchOffTheVerdictsAreTodays(_ choice: CullSettings) throws {
        var off = choice
        off.keepsBracketsWhole = false
        let today = Cull.verdicts(try CullTests.shoot(), settings: choice)
        let bracketed = try Self.shootAsBrackets()
        #expect(Cull.verdicts(bracketed, settings: off) == today)
        // The headers do hold brackets: with the switch on the verdicts are not today's.
        #expect(Cull.verdicts(bracketed, settings: choice) != today)
    }

    @Test(arguments: settings) func withNoBracketFoundTheVerdictsAreTodays(_ choice: CullSettings) throws {
        let today = Cull.verdicts(try CullTests.shoot(), settings: choice)
        let oneExposure = try Self.shootAtOneExposure()
        #expect(Cull.verdicts(oneExposure, settings: choice) == today)
        #expect(today.allSatisfy { $0.bracket == nil })
    }

    @Test func theDefaultKeepsBracketsWhole() {
        #expect(CullSettings().keepsBracketsWhole)
        #expect(CullSettings(keepsBracketsWhole: false) != CullSettings())
    }

    @Test func aBracketShotAsABurstIsKeptWhole() throws {
        // Three frames a tenth of a second apart, the same picture: the dark one fails on its own score, the bright one
        // reads as soft, and the cull would keep one and leave the rest as the same moment.
        let frames = [
            Self.frame("DSC1.ARW", at: 0, face: 0.6, stops: 0),
            Self.frame("DSC2.ARW", at: 0.1, aesthetics: -0.2, stops: -2),
            Self.frame("DSC3.ARW", at: 0.2, face: 0.2, stops: 2),
        ]
        let today = Cull.verdicts(frames, settings: Self.off)
        #expect(today.map(\.reason) == [nil, .failed, .softFocus])
        #expect(today.allSatisfy { $0.bracket == nil })

        let whole = Cull.verdicts(frames)
        #expect(whole.allSatisfy { $0.keep })
        #expect(Set(whole.map(\.burst)) == [0])
        let bracket = try #require(whole.first?.bracket)
        #expect(whole.allSatisfy { $0.bracket == bracket })
        #expect(bracket.paths == ["DSC1.ARW", "DSC2.ARW", "DSC3.ARW"])
        #expect(bracket.count == 3)
        #expect(bracket.base == 0)
        #expect(zip(bracket.stops, [0, -2, 2]).allSatisfy { abs($0 - $1) < 1e-9 })
    }

    @Test func noFrameOfABracketIsTheSameMoment() {
        let frames = (0..<5).map { Self.frame("DSC\($0).ARW", at: Double($0) * 0.1, face: 0.5 + Double($0) / 100, stops: Double($0 - 2)) }
        #expect(Cull.verdicts(frames, settings: Self.off).filter(\.keep).count == 1)
        let whole = Cull.verdicts(frames)
        #expect(whole.allSatisfy { $0.keep && $0.bracket?.count == 5 && $0.bracket?.base == 2 })
    }

    @Test func aBracketNeitherJoinsNorAnchorsANeighboursBurst() {
        // A frame just before the bracket and one just after, all one picture and 0.3 s apart end to end: today one
        // burst, whose keeper leaves the rest as the same moment.
        let frames = [
            Self.frame("DSC1.ARW", at: 0, face: 0.5),
            Self.frame("DSC2.ARW", at: 0.05, face: 0.9, stops: -1),
            Self.frame("DSC3.ARW", at: 0.1, face: 0.4, stops: 0),
            Self.frame("DSC4.ARW", at: 0.15, face: 0.4, stops: 1),
            Self.frame("DSC5.ARW", at: 0.3, face: 0.45),
        ]
        let today = Cull.verdicts(frames, settings: Self.off)
        #expect(today.map(\.burst) == [0, 0, 0, 0, 0])
        #expect(today.filter(\.keep).map(\.path) == ["DSC2.ARW"])

        let whole = Cull.verdicts(frames)
        #expect(whole.map(\.burst) == [0, 1, 1, 1, 2])
        #expect(whole.allSatisfy { $0.keep })
        #expect(whole.map { $0.bracket?.count } == [nil, 3, 3, 3, nil])
    }

    @Test func aBurstEitherSideOfABracketIsCulledAsToday() {
        let before = [Self.frame("DSC1.ARW", at: 0, face: 0.7), Self.frame("DSC2.ARW", at: 0.1, face: 0.5)]
        let bracket = [Self.frame("DSC3.ARW", at: 3, stops: -1), Self.frame("DSC4.ARW", at: 3.1, stops: 1)]
        let after = [Self.frame("DSC5.ARW", at: 6, face: 0.5), Self.frame("DSC6.ARW", at: 6.1, face: 0.7)]
        let whole = Cull.verdicts(before + bracket + after)
        #expect(whole.map(\.reason) == [nil, .sameMoment(keeper: "DSC1.ARW"), nil, nil, .sameMoment(keeper: "DSC6.ARW"), nil])
        #expect(whole.map(\.burst) == [0, 0, 1, 1, 2, 2])
    }

    @Test func twoBracketsBackToBackAreTwoBursts() {
        let frames = [0, -1, 1, 0, -1, 1].enumerated().map { Self.frame("DSC\($0.offset).ARW", at: Double($0.offset) * 0.1, stops: Double($0.element)) }
        let whole = Cull.verdicts(frames)
        #expect(whole.map(\.burst) == [0, 0, 0, 1, 1, 1])
        #expect(whole.map { $0.bracket?.paths.first } == ["DSC0.ARW", "DSC0.ARW", "DSC0.ARW", "DSC3.ARW", "DSC3.ARW", "DSC3.ARW"])
    }

    @Test func theBracketIsFoundInCaptureOrderWhateverTheInputOrder() {
        let frames = [0, -2, 2].enumerated().map { Self.frame("DSC\($0.offset).ARW", at: Double($0.offset) * 0.1, stops: Double($0.element)) }
        let verdicts = Cull.verdicts(frames)
        #expect(Cull.verdicts(frames.reversed()) == verdicts)
        #expect(verdicts.first?.bracket?.paths == ["DSC0.ARW", "DSC1.ARW", "DSC2.ARW"])
    }

    @Test func theFinderReadsTheInputsCaptureTime() {
        // The header's own time, here none, gives way to the time the cull orders the frame by.
        let frames = [Self.frame("DSC1.ARW", at: 0, stops: -1), Self.frame("DSC2.ARW", at: 0.1, stops: 1)]
        #expect(frames.allSatisfy { $0.info?.captureDate == nil })
        #expect(Cull.verdicts(frames).allSatisfy { $0.bracket?.count == 2 })
    }

    @Test func aFrameWithoutAHeaderIsInNoBracket() {
        var frames = [Self.frame("DSC1.ARW", at: 0, stops: -2), Self.frame("DSC2.ARW", at: 0.1, stops: 0), Self.frame("DSC3.ARW", at: 0.2, stops: 2)]
        frames[1].info = nil
        #expect(Cull.verdicts(frames).allSatisfy { $0.bracket == nil })
    }

    @Test func settingsSavedBeforeTheSwitchKeepBracketsWhole() throws {
        let saved = try JSONEncoder().encode(CullSettings(burstGap: 0.6, leavesEyesClosed: false, keepsBracketsWhole: false))
        var old = try #require(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        #expect(old["keepsBracketsWhole"] as? Bool == false)
        old["keepsBracketsWhole"] = nil
        let read = try JSONDecoder().decode(CullSettings.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(read == CullSettings(burstGap: 0.6, leavesEyesClosed: false))
        #expect(read.keepsBracketsWhole)

        let unchanged = try JSONDecoder().decode(CullSettings.self, from: saved)
        #expect(unchanged.keepsBracketsWhole == false)
        // The thresholds are as required as they were.
        old["burstGap"] = nil
        let withoutAThreshold = try JSONSerialization.data(withJSONObject: old)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(CullSettings.self, from: withoutAThreshold) }
    }
}

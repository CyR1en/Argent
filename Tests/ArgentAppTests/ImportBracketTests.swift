import ArgentCore
import ArgentRoll
import Foundation
import Testing
@testable import ArgentApp

/// An import's review with a bracket on the card: each of its frames says `Bracket of 3`, all three go together, and
/// the Cull section's Keep brackets whole switch is kept with the other cull settings.
@MainActor @Suite struct ImportBracketTests {
    static let card = Card(volume: URL(fileURLWithPath: "/Volumes/Untitled"), name: "Untitled", rawCount: 5)

    /// A header at `stops` over 1/1000 s, f/8, ISO 100, from one body and lens.
    static func header(stops: Double) -> ARWFrameInfo {
        var lens = LensMetadata()
        lens.lensModel = "FE 24-70mm F2.8 GM II"
        lens.focalLength = 35
        return ARWFrameInfo(model: "ILCE-7M4", exposureTime: pow(2, stops) / 1000, fNumber: 8, iso: 100, lensMetadata: lens)
    }

    /// DSC1 alone; DSC2 to DSC4 a bracket shot as fast as a burst, one picture, its dark frame failing on its own score;
    /// DSC5 alone. Without the bracket the cull keeps DSC3 and leaves DSC2 and DSC4.
    static func inputs() -> [CullInput] {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func input(_ number: Int, seconds: Double, face: Double = 0.5, aesthetics: Double = 0.5, print: [Float], stops: Double? = nil) -> CullInput {
            CullInput(path: "DSC\(number).ARW", captureDate: start.addingTimeInterval(seconds),
                      scores: PreviewScores(faceQuality: face, aesthetics: aesthetics, featurePrint: print), info: stops.map(header))
        }
        return [
            input(1, seconds: 0, print: [1, 0, 0]),
            input(2, seconds: 10, aesthetics: -0.2, print: [0, 1, 0], stops: -2),
            input(3, seconds: 10.1, face: 0.6, print: [0, 1, 0], stops: 0),
            input(4, seconds: 10.2, print: [0, 1, 0], stops: 2),
            input(5, seconds: 20, print: [0, 0, 1]),
        ]
    }

    static let bracket = ["DSC2.ARW", "DSC3.ARW", "DSC4.ARW"]

    static func review(settings: CullSettings = CullSettings(), culling: Bool = true,
                       alreadyImported: [ImportFrame.ID: AlreadyImportedMatch] = [:]) -> ImportReview {
        ImportReview(card: card, frames: inputs(), headers: [], settings: settings, culling: culling, alreadyImported: alreadyImported)
    }

    @Test func eachFrameOfABracketSaysSoAndIsImported() {
        let review = Self.review()
        for id in Self.bracket {
            #expect(review.badge(id) == .bracket(count: 3))
            #expect(review.isKept(id))
            #expect(review.bracket(id)?.paths == Self.bracket)
        }
        #expect(review.badge("DSC1.ARW") == nil && review.badge("DSC5.ARW") == nil)
        #expect(review.importCount == 5)
        #expect(review.summary == "All 5 to import")
        #expect(ImportBadge.bracket(count: 3).text == "Bracket of 3")
        #expect(ImportBadge.bracket(count: 3).symbol == "rectangle.stack")
    }

    @Test func withTheSwitchOffTheReviewIsAsBefore() {
        let off = Self.review(settings: CullSettings(keepsBracketsWhole: false))
        var stripped = Self.inputs()
        for index in stripped.indices { stripped[index].info = nil }
        let before = ImportReview(card: Self.card, frames: stripped, headers: [], settings: CullSettings())
        for frame in before.frames {
            #expect(off.badge(frame.id) == before.badge(frame.id), "\(frame.id)")
            #expect(off.isKept(frame.id) == before.isKept(frame.id), "\(frame.id)")
            #expect(off.bracket(frame.id) == nil)
        }
        #expect(off.badge("DSC2.ARW") == .reason(.failed))
        #expect(off.badge("DSC4.ARW") == .reason(.sameMoment(keeper: "DSC3.ARW")))
        #expect(off.importCount == 3)

        // A click on one frame sends it alone.
        var review = off
        review.toggle("DSC3.ARW")
        #expect(!review.isKept("DSC3.ARW") && !review.isKept("DSC2.ARW") && !review.isKept("DSC4.ARW"))
        #expect(review.importCount == 2)
    }

    @Test func turningTheSwitchOffAndOnJudgesTheFramesAgain() {
        var review = Self.review()
        review.judge(with: CullSettings(keepsBracketsWhole: false))
        #expect(review.importCount == 3)
        #expect(review.badge("DSC3.ARW") == nil)
        review.judge(with: CullSettings())
        #expect(review.importCount == 5)
        #expect(review.badge("DSC3.ARW") == .bracket(count: 3))
    }

    @Test func withTheCullOffNoFrameSaysBracket() {
        let review = Self.review(culling: false)
        #expect(review.importCount == 5)
        #expect(Self.bracket.allSatisfy { review.badge($0) == nil && review.bracket($0) == nil })
    }

    @Test func aClickSendsTheWholeBracket() {
        var review = Self.review()
        review.toggle("DSC3.ARW")
        #expect(review.selection == "DSC3.ARW")
        for id in Self.bracket {
            #expect(!review.isKept(id))
            #expect(review.badge(id) == .changedToLeft(place: "on the card"))
        }
        #expect(review.importCount == 2)

        review.toggle("DSC4.ARW")
        #expect(Self.bracket.allSatisfy { review.isKept($0) && review.badge($0) == .bracket(count: 3) })
        #expect(review.importCount == 5)
    }

    @Test func spaceAndSeveralSelectedSendTheirBracketsToo() {
        var review = Self.review()
        review.selection = "DSC1.ARW"
        review.click("DSC2.ARW", .toggle)
        #expect(review.selected == ["DSC1.ARW", "DSC2.ARW"])
        review.toggleSelected()
        #expect(review.importCount == 1)
        #expect(review.keepers.map(\.id) == ["DSC5.ARW"])

        review.setKept(true, for: ["DSC4.ARW"])
        #expect(review.importCount == 4)
        #expect(review.withBrackets(["DSC5.ARW", "DSC4.ARW", "DSC2.ARW"]) == ["DSC5.ARW", "DSC2.ARW", "DSC3.ARW", "DSC4.ARW"])
    }

    @Test func aFrameAlreadyInARollSaysThatInsteadOfItsBracket() {
        let match = AlreadyImportedMatch(rollID: UUID(), rollName: "Kyoto")
        let review = Self.review(alreadyImported: ["DSC2.ARW": match])
        #expect(review.badge("DSC2.ARW") == .alreadyInRoll)
        #expect(!review.isKept("DSC2.ARW"))
        #expect(review.badge("DSC3.ARW") == .bracket(count: 3) && review.isKept("DSC3.ARW"))
    }

    @Test func theCellSaysTheBracketAndThatAClickSendsAllOfIt() throws {
        var review = Self.review()
        let frame = try #require(review.frames.first { $0.id == "DSC3.ARW" })
        let kept = ImportCellInputs(frame: frame, review: review, width: 160)
        #expect(kept.bracket == 3)
        #expect(ImportCell.accessibilityText(kept) == "DSC3, to import, bracket of 3")
        #expect(ImportCell.helpText(kept) == "To import, one of a bracket of 3. Click to leave all 3 on the card.")

        review.toggle("DSC3.ARW")
        let left = ImportCellInputs(frame: frame, review: review, width: 160)
        #expect(ImportCell.accessibilityText(left) == "DSC3, left on the card, changed, bracket of 3")
        #expect(ImportCell.helpText(left) == "Left on the card. Click to import all 3 frames of its bracket.")

        let alone = try #require(review.frames.first { $0.id == "DSC1.ARW" })
        #expect(ImportCellInputs(frame: alone, review: review, width: 160).bracket == nil)
    }

    @Test func theMenuOnABracketFrameSaysAndSendsAllOfIt() throws {
        try Self.withModel { model in
            model.importSession = .reviewing(Self.review())
            defer { model.importSession = .idle }
            let entries = ImportMenu.entries(on: "DSC2.ARW", model: model)
            #expect(entries.titles == ["Import 3 Frames", "Leave 3 Frames on the Card", "—", "Select All"])
            if case .reviewing(let review) = model.importSession { #expect(review.selection == "DSC2.ARW") }
            entries.entry("import.leave")?.choose()
            guard case .reviewing(let review) = model.importSession else {
                Issue.record("not reviewing")
                return
            }
            #expect(Self.bracket.allSatisfy { !review.isKept($0) })
            #expect(ImportMenu.entries(on: "DSC1.ARW", model: model).titles == ["Import", "Leave on the Card", "—", "Select All"])
        }
    }

    @Test func theSwitchJudgesTheReviewAgainAndIsKeptForTheNextLaunch() throws {
        try Self.withModel { model in
            model.importSession = .reviewing(Self.review())
            defer { model.importSession = .idle }
            #expect(model.isImportCullDefault)
            model.importSettings.cull.keepsBracketsWhole = false
            guard case .reviewing(let review) = model.importSession else {
                Issue.record("not reviewing")
                return
            }
            #expect(review.importCount == 3 && review.badge("DSC2.ARW") == .reason(.failed))
            #expect(!model.isImportCullDefault)
            #expect(ImportSettings(defaults: .standard).cull.keepsBracketsWhole == false)

            model.resetImportCull()
            #expect(model.importSettings.cull.keepsBracketsWhole)
            #expect(ImportSettings(defaults: .standard).cull.keepsBracketsWhole)
            #expect(model.importSession.isReviewingBracket(of: 3, at: "DSC2.ARW"))
        }
    }

    @Test func settingsSavedBeforeTheSwitchKeepBracketsWhole() throws {
        let defaults = ScratchDefaults()
        var settings = ImportSettings()
        settings.cull.burstGap = BurstGapChoice.long.seconds
        settings.cull.keepsBracketsWhole = false
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
        var cull = try #require(object["cull"] as? [String: Any])
        cull["keepsBracketsWhole"] = nil
        object["cull"] = cull
        defaults.set(try JSONSerialization.data(withJSONObject: object), forKey: ImportSettings.key)

        let read = ImportSettings(defaults: defaults)
        #expect(read.cull.keepsBracketsWhole)
        #expect(BurstGapChoice(read.cull) == .long)
    }

    @Test func aSwitchSavedOffReadsBackOff() {
        let defaults = ScratchDefaults()
        var settings = ImportSettings()
        settings.cull.keepsBracketsWhole = false
        settings.save(to: defaults)
        #expect(ImportSettings(defaults: defaults) == settings)
        #expect(ImportSettings(defaults: defaults).cull.keepsBracketsWhole == false)
    }

    /// A model whose library is a scratch folder; the import settings it saves to the standard defaults are put back.
    private static func withModel(_ body: (RollModel) throws -> Void) throws {
        let saved = UserDefaults.standard.data(forKey: ImportSettings.key)
        defer { UserDefaults.standard.set(saved, forKey: ImportSettings.key) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("import-brackets-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = RollModel(bookmarks: BookmarkStore(file: folder.appendingPathComponent("bookmarks.json"), securityScoped: false),
                              stocksDirectory: folder, decisions: AutoDecisionStore(library: folder), flagStore: FlagStore(library: folder),
                              recipeLibrary: folder, previewCache: folder.appendingPathComponent("Linear Previews"), digestsFile: nil,
                              presetStore: PresetStore(folder: folder.appendingPathComponent("Presets", isDirectory: true)))
        model.importSettings = ImportSettings()
        try body(model)
    }
}

private extension ImportSession {
    func isReviewingBracket(of count: Int, at id: ImportFrame.ID) -> Bool {
        if case .reviewing(let review) = self { review.badge(id) == .bracket(count: count) } else { false }
    }
}

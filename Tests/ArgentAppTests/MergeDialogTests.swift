import ArgentCore
import CoreGraphics
import Foundation
import Metal
import Testing
@testable import ArgentApp
@testable import ArgentRoll

/// The merge dialog and the act of merging (docs/bracket-merge-plan.md, 4.2 to 4.4; package E2), from `begin…` to the roll's
/// state, on `BracketSynth`'s brackets of the CC0 uncompressed sample where `scripts/fetch-samples.sh` has fetched it: each
/// session's lines, ticks, base and press and hold; the refusals and the member left out; Edit Merge…; Merge Brackets…;
/// cancelling at each stage; and a Separate that frees a raw another merge was refused for, on headers alone.
@MainActor @Suite(.serialized) struct MergeDialogTests {
    typealias Auto = AutoDecisionStateTests

    // MARK: Fixtures

    nonisolated static let sample = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("samples/ILCE-7M4_DSC06673_FullFrame-Raw-Uncompressed.ARW")
    nonisolated static var hasSample: Bool { FileManager.default.fileExists(atPath: sample.path) }

    /// Three frames two stops apart, 0.3 s apart, not moved: a bracket on a tripod.
    static let tripod = [
        BracketSynth.Member(stops: -2),
        BracketSynth.Member(stops: 0, secondsAfterFirst: 0.3),
        BracketSynth.Member(stops: 2, secondsAfterFirst: 0.6),
    ]

    /// Three frames whose third's header says a stop over the base when its pixels are the base's exposure: the planner
    /// leaves it out. Its first two alone make a bracket.
    static let liar = [
        BracketSynth.Member(stops: -1.5),
        BracketSynth.Member(stops: 0, secondsAfterFirst: 0.3),
        BracketSynth.Member(stops: 0, secondsAfterFirst: 0.6, headerStops: 1),
    ]

    /// A minute after the others, so it is a bracket of its own: two frames whose second's header lies, which the planner
    /// refuses, saying so.
    static let lyingPair = [
        BracketSynth.Member(stops: 0, secondsAfterFirst: 60),
        BracketSynth.Member(stops: 0, secondsAfterFirst: 60.3, headerStops: 1),
    ]

    /// Two minutes after the first: a second bracket the planner takes.
    static let second = [
        BracketSynth.Member(stops: 0, secondsAfterFirst: 120),
        BracketSynth.Member(stops: 2, secondsAfterFirst: 120.3),
    ]

    /// The brackets, written once a run into a folder of their own and cloned into each test's roll: a member is 50 MB, and
    /// its modelled noise takes seconds to make.
    static func written(_ members: [BracketSynth.Member], first: Int) throws -> [URL] {
        let key = "\(first)-" + members.map { "\($0.stops),\($0.shift.x),\($0.shift.y),\($0.secondsAfterFirst),\($0.headerStops ?? .nan)" }
            .joined(separator: ";")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-merge-dialog-brackets", isDirectory: true)
            .appendingPathComponent(String(fnv1a(key), radix: 16), isDirectory: true)
        let names = (0..<members.count).map { String(format: "DSC%05d.ARW", first + $0) }
        if names.allSatisfy({ FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }) {
            return names.map { folder.appendingPathComponent($0) }
        }
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try BracketSynth.write(from: sample, into: folder, members: members, noise: .modelled(seed: 3), firstNumber: first)
    }

    /// FNV-1a, 64 bits: a name for the members that is the same in every run, as `hashValue` is not.
    static func fnv1a(_ text: String) -> UInt64 {
        text.utf8.reduce(0xcbf2_9ce4_8422_2325) { ($0 ^ UInt64($1)) &* 0x0000_0100_0000_01b3 }
    }

    /// A roll holding `brackets` in turn, numbered from DSC04101, with the toy stock; the frames `withRoll` writes go.
    static func withBrackets(_ brackets: [[BracketSynth.Member]], _ body: (Auto.Fixture, [[URL]]) async throws -> Void) async throws {
        try await Auto.withRoll { fixture in
            for name in Auto.names { try FileManager.default.removeItem(at: fixture.raw(Auto.names.firstIndex(of: name)!)) }
            var first = 4101, rolls: [[URL]] = []
            for members in brackets {
                let made = try written(members, first: first)
                rolls.append(try made.map { url in
                    let copy = fixture.roll.appendingPathComponent(url.lastPathComponent)
                    try FileManager.default.copyItem(at: url, to: copy)
                    return copy
                })
                first += members.count
            }
            try await body(fixture, rolls)
        }
    }

    /// Opens the roll, each frame measured at once as frame `id` of `Auto.analysis`, and the planner reading the fresh copies
    /// without waiting for them to settle.
    static func open(_ fixture: Auto.Fixture, in model: RollModel) async throws {
        model.measureFrame = { frame in
            guard let source = SourceStamp.of(frame.url) else { return .stopped }
            return .measured(FrameMeasurement(analysis: Auto.analysis(frame.id % Auto.names.count), source: source), nil)
        }
        model.merging.makePlanner = { try MergePlanner(decoderChoices: $0, digests: SourceDigests(settle: 0)) }
        model.merging.separateFile = MergeRollTests.trashing(into: fixture.folder.appendingPathComponent("Trash"))
        await model.open(fixture.roll)
        if let restoration = model.manualRestoreTask { await restoration.value }
        await model.merging.declinedRead?.value
        _ = try #require(model.films)
    }

    static func close(_ model: RollModel) {
        model.endMerge()
        model.stopDevelop()
        model.analysisTask?.cancel()
        model.clearManualSession()
    }

    /// Waits for `condition`, a decode and a fit of three 33-megapixel raws in a debug build being seconds.
    static func until(_ what: Comment, seconds: Double = 600, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(condition(), what)
    }

    static func planned(_ model: RollModel, row: Int = 0) async throws -> MergeRow {
        try await until("the bracket is planned") {
            guard let row = model.mergeDialog?.rows[safe: row] else { return false }
            return row.phase == .planned || row.phase == .refused
        }
        return try #require(model.mergeDialog?.rows[safe: row])
    }

    /// The folder's files by name, with their sizes and SHA-256 for the RAW files.
    static func contents(_ folder: URL) throws -> [String: String] {
        var files: [String: String] = [:]
        for url in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            files[url.lastPathComponent] = url.pathExtension == "ARW" ? try SourceDigests.read(url).sha256 : "present"
        }
        return files
    }

    static func names(_ model: RollModel) -> [String] { (model.roll?.frames ?? []).map(\.name) }

    /// The roll's own URLs for `urls`, by name: the scanner's, which name the temporary folder by its real path.
    static func inRoll(_ urls: [URL], _ model: RollModel) throws -> [URL] {
        try urls.map { url in try #require(model.roll?.frames.first { $0.url.lastPathComponent == url.lastPathComponent }).url }
    }

    // MARK: Merge Selected Frames…

    @Test(.enabled(if: MergeDialogTests.hasSample))
    func mergeSelectedFramesShowsTheBracketAndTheMergedFrameTakesItsPlace() async throws {
        try await Self.withBrackets([Self.tripod]) { fixture, brackets in
            let model = fixture.model()
            try await Self.open(fixture, in: model)
            defer { Self.close(model) }
            let frames = try #require(model.roll?.frames), urls = try Self.inRoll(brackets[0], model)
            #expect(model.rollBrackets.map(\.count) == [3])
            let before = try Self.contents(fixture.roll)

            let asked = ContinuousClock.now
            model.beginMerge(frames)
            let dialog = try #require(model.mergeDialog)
            #expect(dialog.kind == .frames && model.mergeSession == .frames(frames.map(\.url)))
            // While the planner works: the base's picture, and one line with the count.
            #expect(MergeWords.title(dialog, row: dialog.rows[0]) == "Merge 3 frames")
            #expect(MergeWords.status(dialog, row: dialog.rows[0]).hasPrefix("Lining up 3 frames…"))
            #expect(model.mergeConfirmRefusal == "The frames are still being lined up")
            try await Self.until("the base's picture") { dialog.rows[0].basePicture != nil }
            print("MergeDialogTests: the base's picture up \(ContinuousClock.now - asked) after asking")
            var row = try await Self.planned(model)
            print("MergeDialogTests: three frames planned \(ContinuousClock.now - asked) after asking")
            try await Self.until("the merged picture") { dialog.rows[0].picture != nil }
            print("MergeDialogTests: the merged picture up \(ContinuousClock.now - asked) after asking")
            row = dialog.rows[0]

            let stock = try #require(model.stock(for: frames[1])).displayName
            #expect(row.refusal == nil && row.base == urls[1])
            #expect(MergeWords.subtitle(row, model: model) == "DSC04101 to DSC04103 · 4 stops apart · \(stock)")
            #expect(MergeWords.status(dialog, row: row) == "Frames line up")
            let stops = MergeWords.stops(of: row)
            #expect(row.frames.map { MergeWords.memberCaption($0, stops: stops[$0.url] ?? .nan, leftOut: false).components(separatedBy: " · ")[0] }
                    == ["\u{2212}2 EV", "0 EV", "+2 EV"])
            #expect(MergeWords.primary(dialog) == "Merge" && model.mergeConfirmRefusal == nil)
            #expect(MergeWords.pictureTag(dialog, row: row) == "All 3 frames")
            // A tripod bracket: no movement to show.
            #expect(row.moved == nil || row.plan?.movedRegions == 0)

            // Press and hold: the frame alone, through the base's look.
            model.holdMergeMember(urls[0])
            try await Self.until("the frame alone") { dialog.rows[0].held[urls[0]] != nil }
            #expect(MergeWords.pictureTag(dialog, row: dialog.rows[0]) == "DSC04101 alone")
            model.holdMergeMember(nil)
            #expect(MergeWords.pictureTag(dialog, row: dialog.rows[0]) == "All 3 frames")

            // A tick: the frame leaves the merge, from the decodes the plan holds.
            let replanned = ContinuousClock.now
            model.toggleMergeMember(urls[2])
            #expect(dialog.rows[0].phase == .replanning && !dialog.rows[0].isIncluded(urls[2]))
            #expect(model.mergeConfirmRefusal == "The frames are still being lined up")
            row = try await Self.planned(model)
            print("MergeDialogTests: planned again without a frame in \(ContinuousClock.now - replanned)")
            #expect(row.includedCount == 2 && !row.isIncluded(urls[2]) && row.refusal == nil)
            #expect(MergeWords.title(dialog, row: row) == "Merge 2 frames")
            #expect(MergeWords.subtitle(row, model: model) == "DSC04101 to DSC04103 · 2 stops apart · \(stock)")
            try await Self.until("the picture of two") { MergeWords.pictureTag(dialog, row: dialog.rows[0]) == "2 of 3 frames" }
            // The base's tick cannot be taken off.
            model.toggleMergeMember(urls[1])
            #expect(dialog.rows[0].phase == .planned)
            model.toggleMergeMember(urls[2])
            row = try await Self.planned(model)
            #expect(row.includedCount == 3)

            // Use as Base.
            model.useMergeBase(urls[0])
            row = try await Self.planned(model)
            #expect(row.base == urls[0])
            let fromFirst = MergeWords.stops(of: row)
            #expect(row.frames.map { RollModel.stopsText(fromFirst[$0.url] ?? .nan) } == ["0 EV", "+2 EV", "+4 EV"])
            model.useMergeBase(urls[1])
            row = try await Self.planned(model)
            #expect(row.base == urls[1])

            // Merge: the members leave, the merged frame arrives in their place, selected.
            let decision = try #require(await model.settledDecision())
            // The base is flagged: its flag goes to the merged frame (docs/bracket-merge-plan.md, 3.2).
            model.setFlag(true, for: frames[1])
            let merging = ContinuousClock.now
            model.confirmMerge()
            #expect(model.mergeDialog == nil && model.mergeSession == nil)
            #expect(model.clipboardNotice?.text == "Merging 3 frames…" && model.mergeNoticeOffer?.stopsMerge == true)
            await model.frameMoveTask?.value
            await model.merging.arrivalRestore?.value
            print("MergeDialogTests: merged and in the roll \(ContinuousClock.now - merging) after Merge")
            #expect(Self.names(model) == ["DSC04101-merged"])
            let merged = try #require(model.roll?.frames.first)
            #expect(merged.isMerged && model.selectedFrame?.url == merged.url)
            #expect(model.isFlagged(merged))
            #expect(model.clipboardNotice?.text == "3 frames merged into DSC04101-merged")
            #expect(model.mergeNoticeOffer?.separates == merged.url)
            // No RAW file written, moved or renamed; the document beside them.
            var after = before
            after["DSC04101-merged.argentmerge"] = "present"
            #expect(try Self.contents(fixture.roll) == after)
            // Auto admits the merged frame: the decision keeps its revision.
            let admitted = try #require(await model.settledDecision())
            #expect(admitted.revision == decision.revision && admitted.aims[merged.url] != nil)

            // The notice's Separate: the frames as they were.
            model.separateFromNotice()
            await model.frameMoveTask?.value
            await model.merging.arrivalRestore?.value
            #expect(Self.names(model) == ["DSC04101", "DSC04102", "DSC04103"])
            #expect(try Self.contents(fixture.roll) == before)
            #expect(model.selectedFrame?.url.lastPathComponent == "DSC04102.ARW")
            // The base has its own flag again, and the frames beside it none.
            #expect((model.roll?.frames ?? []).map(model.isFlagged) == [false, true, false])
        }
    }

    // MARK: Refusals and a member left out

    @Test(.enabled(if: MergeDialogTests.hasSample))
    func aRefusalTakesTheStatusLineAndAMemberThatDoesNotLineUpIsLeftOut() async throws {
        try await Self.withBrackets([Self.liar]) { fixture, brackets in
            let model = fixture.model()
            try await Self.open(fixture, in: model)
            defer { Self.close(model) }
            let frames = try #require(model.roll?.frames), urls = try Self.inRoll(brackets[0], model)

            // Two frames the second of which is not at its header's exposure: the refusal in the status line's place, and
            // Merge refused with it.
            model.beginMerge([frames[1], frames[2]])
            var row = try await Self.planned(model)
            let dialog = try #require(model.mergeDialog)
            let refusal = MergePlanner.Refusal.exposuresDisagree("DSC04103").description
            #expect(refusal == "DSC04103's exposure is not the one its header gives")
            #expect(row.phase == .refused && row.refusal == refusal)
            #expect(MergeWords.status(dialog, row: row) == refusal && model.mergeConfirmRefusal == refusal)
            model.confirmMerge()
            #expect(model.mergeDialog === dialog && model.frameMoveTask == nil)
            model.endMerge()

            // All three: the liar is left out, unticked, with its line.
            model.beginMerge(frames)
            row = try await Self.planned(model)
            let three = try #require(model.mergeDialog)
            let leftOut = "DSC04103's exposure is not the one its header gives, and was left out"
            #expect(row.refusal == nil && row.leftOut(urls[2])?.line == leftOut)
            #expect(!row.isIncluded(urls[2]) && row.isIncluded(urls[0]) && row.isIncluded(urls[1]))
            #expect(MergeWords.memberCaption(frames[2], stops: 0, leftOut: true) == "Left out")
            #expect(MergeWords.title(three, row: row) == "Merge 2 frames")
            // Its tick does nothing.
            model.toggleMergeMember(urls[2])
            #expect(three.rows[0].phase == .planned)

            // The other frame off leaves the base alone: refused, the status line says so, and Merge with it.
            model.toggleMergeMember(urls[0])
            row = try await Self.planned(model)
            let one = MergePlanner.Refusal.count(1).description
            #expect(row.refusal == one && MergeWords.status(three, row: row) == one && model.mergeConfirmRefusal == one)
            #expect(!row.isIncluded(urls[0]))
            model.toggleMergeMember(urls[0])
            row = try await Self.planned(model)
            #expect(row.refusal == nil && model.mergeConfirmRefusal == nil)

            // Merged: the notice is the left-out line, what was merged in Details. The frame left out is a member all the
            // same, as a fresh open has it (docs/bracket-merge-plan.md, 3), which Edit Merge… can take in again.
            model.confirmMerge()
            await model.frameMoveTask?.value
            await model.merging.arrivalRestore?.value
            #expect(Self.names(model) == ["DSC04101-merged"])
            #expect(model.roll?.frames.first?.merge?.document.members.map(\.isIncluded) == [true, true, false])
            let notice = try #require(model.clipboardNotice)
            #expect(notice.text == leftOut && notice.details == ["2 frames merged into DSC04101-merged"])
            #expect(model.mergeNoticeOffer?.separates == model.roll?.frames.first?.url)
        }
    }

    // MARK: Merge Brackets…

    @Test(.enabled(if: MergeDialogTests.hasSample))
    func mergeBracketsPlansEachInTurnAndMergesThoseTicked() async throws {
        try await Self.withBrackets([Self.tripod, Self.lyingPair]) { fixture, brackets in
            let model = fixture.model()
            try await Self.open(fixture, in: model)
            defer { Self.close(model) }
            #expect(model.rollBrackets.map(\.count) == [3, 2])
            let before = try Self.contents(fixture.roll)

            model.beginMergeBrackets()
            let dialog = try #require(model.mergeDialog)
            #expect(dialog.kind == .brackets && dialog.openRow == nil && dialog.rows.count == 2)
            #expect(MergeWords.listSubtitle(dialog, model: model) == "2 brackets · 5 frames in Roll")
            try await Self.until("the first bracket being lined up") { MergeWords.listStatus(dialog) == "Lining up brackets… 1 of 2" }
            #expect(model.mergeConfirmRefusal == "The brackets are still being lined up")
            try await Self.until("both brackets planned") { dialog.isPlanned }
            #expect(MergeWords.listStatus(dialog) == nil)
            let first = dialog.rows[0], refused = dialog.rows[1]
            #expect(first.canMerge && first.isTicked && first.plan?.holdsDecodes == false)
            #expect(MergeWords.rowDetail(first) == "3 frames · 4 stops apart · on a tripod")
            #expect(refused.phase == .refused && !refused.isTicked)
            #expect(MergeWords.rowDetail(refused) == MergePlanner.Refusal.exposuresDisagree("DSC04105").description)
            // A refused row cannot be ticked.
            model.tickMergeRow(1, true)
            #expect(!dialog.rows[1].isTicked)
            #expect(MergeWords.primary(dialog) == "Merge 1")
            #expect(MergeWords.footnote(dialog, model: model) == "5 frames become 3. The RAW files stay in the roll.")

            // A row opened is the dialog for one bracket, planned again with its decodes; Done goes back to the list.
            model.openMergeRow(0)
            #expect(dialog.openRow == 0 && MergeWords.primary(dialog) == "Done")
            try await Self.until("the bracket opened planned again") {
                dialog.rows[0].plan?.holdsDecodes == true && dialog.rows[0].phase == .planned
            }
            let third = try Self.inRoll([brackets[0][2]], model)[0]
            model.toggleMergeMember(third)
            _ = try await Self.planned(model)
            #expect(dialog.rows[0].includedCount == 2)
            model.toggleMergeMember(third)
            _ = try await Self.planned(model)
            model.confirmMerge()
            #expect(model.mergeDialog === dialog && dialog.openRow == nil && dialog.rows[0].plan?.holdsDecodes == false)
            #expect(dialog.rows[0].picture == nil && dialog.rows[0].includedCount == 3)

            // Unticked, nothing to merge.
            model.tickMergeRow(0, false)
            #expect(model.mergeConfirmRefusal == "Tick the brackets to merge" && MergeWords.primary(dialog) == "Merge")
            model.tickMergeRow(0, true)

            model.confirmMerge()
            // One bracket ticked: its frames counted, as for one.
            #expect(model.mergeDialog == nil && model.clipboardNotice?.text == "Merging 3 frames…")
            await model.frameMoveTask?.value
            await model.merging.arrivalRestore?.value
            #expect(Self.names(model) == ["DSC04101-merged", "DSC04104", "DSC04105"])
            let notice = try #require(model.clipboardNotice)
            #expect(notice.text == "1 bracket merged · 5 frames are now 3")
            #expect(notice.detailEntries.map(\.title) == ["DSC04101-merged"])
            #expect(model.mergeNoticeOffer?.separates == nil)
            // The bracket left unticked has had its answer: it is still found, and the roll's notice does not offer it again.
            #expect(model.rollBrackets.map(\.count) == [2])
            #expect(model.merging.declined == [brackets[1].map(\.lastPathComponent)])
            var after = before
            after["DSC04101-merged.argentmerge"] = "present"
            #expect(try Self.contents(fixture.roll) == after)
        }
    }

    // MARK: Edit Merge…

    @Test(.enabled(if: MergeDialogTests.hasSample))
    func editMergeMakesTheMergeAgainInPlaceAndDoneWithNothingChangedWritesNothing() async throws {
        try await Self.withBrackets([Self.tripod]) { fixture, _ in
            let model = fixture.model()
            try await Self.open(fixture, in: model)
            defer { Self.close(model) }
            model.beginMerge(try #require(model.roll?.frames))
            _ = try await Self.planned(model)
            model.confirmMerge()
            await model.frameMoveTask?.value
            await model.merging.arrivalRestore?.value
            let merged = try #require(model.roll?.frames.first { $0.isMerged })
            let document = merged.url
            let written = try Data(contentsOf: document)
            let stamp = try FileManager.default.attributesOfItem(atPath: document.path)[.modificationDate] as? Date
            model.dismissClipboardNotice()

            // Done with nothing changed writes nothing.
            model.beginEditMerge(merged)
            let dialog = try #require(model.mergeDialog)
            #expect(dialog.isEditing && MergeWords.title(dialog, row: dialog.rows[0]) == "Edit DSC04101-merged")
            var row = try await Self.planned(model)
            #expect(row.refusal == nil && row.includedCount == 3 && MergeWords.primary(dialog) == "Done")
            #expect(model.separateFromMergeDialogRefusal == nil)
            model.confirmMerge()
            #expect(model.mergeDialog == nil && model.frameMoveTask == nil && model.clipboardNotice == nil)
            #expect(try Data(contentsOf: document) == written)
            #expect(try FileManager.default.attributesOfItem(atPath: document.path)[.modificationDate] as? Date == stamp)

            // A frame left out: the merged frame is made again in place, from two, and keeps the flag it has.
            model.setFlag(true, for: merged)
            #expect(model.isFlagged(merged))
            model.beginEditMerge(merged)
            row = try await Self.planned(model)
            let members = try #require(merged.merge).members.map(\.url)
            #expect(row.frames.map(\.url) == members)
            model.toggleMergeMember(members[2])
            row = try await Self.planned(model)
            #expect(row.includedCount == 2)
            model.confirmMerge()
            await model.frameMoveTask?.value
            await model.merging.arrivalRestore?.value
            #expect(Self.names(model) == ["DSC04101-merged"] && model.roll?.frames.first?.url == merged.url)
            #expect(model.clipboardNotice?.text == "DSC04101-merged is now made from 2 frames")
            let edited = try MergeDocument.read(document)
            #expect(edited.members.map(\.isIncluded) == [true, true, false])
            #expect(model.roll?.frames.first?.merge?.document == edited)
            // Its document is another size now, and the flag is the frame's all the same.
            #expect(model.roll?.frames.first.map(model.isFlagged) == true)

            // Separate Frames at the footer's leading end.
            model.beginEditMerge(try #require(model.roll?.frames.first))
            model.separateFromMergeDialog()
            #expect(model.mergeDialog == nil)
            await model.frameMoveTask?.value
            await model.merging.arrivalRestore?.value
            #expect(Self.names(model) == ["DSC04101", "DSC04102", "DSC04103"])
            // The merged frame's flag was its own: no raw was flagged, and none is now.
            #expect((model.roll?.frames ?? []).map(model.isFlagged) == [false, false, false])
        }
    }

    // MARK: Cancelling

    struct WriteFailed: LocalizedError {
        var errorDescription: String? { "the disk is full" }
    }

    @Test(.enabled(if: MergeDialogTests.hasSample))
    func cancellingAtEachStageLeavesNothingBehind() async throws {
        try await Self.withBrackets([Self.tripod, Self.second]) { fixture, _ in
            let model = fixture.model()
            try await Self.open(fixture, in: model)
            defer { Self.close(model) }
            let frames = try #require(model.roll?.frames)
            let before = try Self.contents(fixture.roll), names = Self.names(model)
            let tripod = Array(frames[0..<3])

            // Closed while the planner reads.
            model.beginMerge(tripod)
            try await Self.until("the planner reading") { model.mergeDialog?.rows[0].phase == .planning }
            model.endMerge()
            #expect(model.mergeDialog == nil && model.mergeSession == nil && model.mergeBracketsRefusal == nil)
            try await Task.sleep(for: .seconds(1))
            #expect(try Self.contents(fixture.roll) == before && Self.names(model) == names)

            // Closed once planned.
            model.beginMerge(tripod)
            _ = try await Self.planned(model)
            model.endMerge()
            #expect(try Self.contents(fixture.roll) == before)

            // Merge, then the notice's close before anything is written.
            model.beginMerge(tripod)
            _ = try await Self.planned(model)
            model.confirmMerge()
            #expect(model.mergeNoticeOffer?.stopsMerge == true)
            model.stopMerging()
            await model.frameMoveTask?.value
            await model.merging.arrivalRestore?.value
            #expect(try Self.contents(fixture.roll) == before && Self.names(model) == names && model.clipboardNotice == nil)

            // A write that fails names the frame, and leaves the folder and the roll as they were.
            model.merging.write = { _, _ in throw WriteFailed() }
            model.beginMerge(tripod)
            _ = try await Self.planned(model)
            model.confirmMerge()
            await model.frameMoveTask?.value
            await model.merging.arrivalRestore?.value
            #expect(model.clipboardNotice?.text == "DSC04101-merged was not merged: the disk is full")
            #expect(try Self.contents(fixture.roll) == before && Self.names(model) == names)

            // Merge Brackets… stopped between brackets: the first made, the second not written.
            model.merging.write = { plan, library in
                let written = try await MergeWriter.write(plan, library: library)
                await MainActor.run { model.stopMerging() }
                return written
            }
            model.beginMergeBrackets()
            let dialog = try #require(model.mergeDialog)
            try await Self.until("both brackets planned") { dialog.isPlanned }
            #expect(dialog.tickedRows.count == 2 && MergeWords.primary(dialog) == "Merge 2")
            model.confirmMerge()
            await model.frameMoveTask?.value
            await model.merging.arrivalRestore?.value
            #expect(Self.names(model) == ["DSC04101-merged", "DSC04104", "DSC04105"])
            var after = before
            after["DSC04101-merged.argentmerge"] = "present"
            #expect(try Self.contents(fixture.roll) == after)
        }
    }

    // MARK: A Separate frees a raw

    /// A merge document refused because a raw of it is claimed by another merged frame is read again once that one is
    /// separated: its members are all there now, and it is a merged frame in their place. On headers alone.
    @Test func aSeparateReadsAgainAMergeItsFrameClaimedARawOf() async throws {
        try await Auto.withRoll { fixture in
            let first = try writeMergeDocument((0..<3).map(fixture.raw), base: 1)
            let second = try writeMergeDocument((1..<3).map(fixture.raw), base: 0)
            let model = fixture.model(), gate = MeasurementGate()
            gate.analyses[first.lastPathComponent] = Auto.analysis(1)
            gate.analyses[second.lastPathComponent] = Auto.analysis(2)
            model.merging.separateFile = MergeRollTests.trashing(into: fixture.folder.appendingPathComponent("Trash"))
            try await Auto.open(fixture, in: model, through: gate)
            defer { Auto.close(model, gate) }
            await model.merging.declinedRead?.value
            let roll = try #require(model.roll)
            try #require(MergeRollTests.names(roll.frames).first == "DSC01-merged")
            let broken = try #require(roll.brokenMerges.first)
            guard case .claimed(let owner) = broken.problem else {
                Issue.record("\(broken.problem) is not a raw claimed by another merge")
                return
            }
            #expect(owner.lastPathComponent == first.lastPathComponent)
            gate.openAll(roll.frames)

            model.separateFrames(try #require(roll.frames.first))
            await model.frameMoveTask?.value
            await model.merging.arrivalRestore?.value
            gate.openAll(try #require(model.roll?.frames))
            #expect(model.roll?.brokenMerges.isEmpty == true)
            #expect(MergeRollTests.names(model.roll?.frames) == ["DSC01", "DSC02-merged", "DSC04", "DSC05", "DSC06", "DSC07", "DSC08"])
        }
    }

    @Test func editMergeUsesTheMergedFramesOwnStockAndAdjustments() async throws {
        try await Auto.withRoll { fixture in
            try Auto.writeToyStock("alternate", in: fixture.stocks)
            let model = fixture.model(), gate = MeasurementGate()
            let (merged, _) = try await MergeRollTests.openMerged(fixture, in: model, through: gate)
            defer { Auto.close(model, gate) }
            let frames = try #require(model.roll?.frames)
            gate.openAll(frames)
            _ = try #require(await model.settledDecision())
            try #require(model.stockNames.count == 2)
            let rollStock = model.stockIndex, ownStock = 1 - rollStock
            let own = try #require(model.films?.stocks[ownStock])

            model.setStock(ownStock, for: merged)
            model.setRatedAt(.oneStopOver, for: merged)
            model.setLabBalance(.warm, for: merged)
            let baseline = AutomaticBaseline(sourceSHA256: try SourceDigests.read(merged.url).sha256, stockID: own.id,
                                             stockDigest: model.stockDigests[ownStock], controls: model.controls(for: merged),
                                             aim: model.printAim(for: merged), analysisVersion: ExposureAnalysis.currentVersion,
                                             baseRender: Recipe.Render(settings: model.settings(for: merged, stock: ownStock),
                                                                       grain: model.grain(for: merged)))
            model.manualEdits[merged.url] = ManualEdit(adjustments: try ManualAdjustments(exposureEV: 0.75), baseline: baseline)
            let expectedSettings = model.settings(for: merged, stock: ownStock)
            try #require(expectedSettings.manual.adjustments.exposureEV == 0.75)

            model.beginEditMerge(merged)
            let dialog = try #require(model.mergeDialog)
            let row = dialog.rows[0]
            #expect(MergeWords.subtitle(row, model: model).hasSuffix(" · \(own.displayName)"))
            let look = try #require(model.mergeLook(base: merged.baseURL))
            #expect(look.stock.id == own.id)
            #expect(look.settings.ratedAt == expectedSettings.ratedAt)
            #expect(look.settings.labBalance == expectedSettings.labBalance)
            #expect(look.settings.manual.adjustments.exposureEV == 0.75)

            // Switching base to another member keeps the merged frame's own stock and settings.
            let switched = try #require(model.mergeLook(base: merged.rawURLs[0]))
            #expect(switched.stock.id == own.id && switched.settings == look.settings)

            // Retained removals stay in Edit Merge's preview look while Base stays the same, and are stripped if Base changes.
            let patch = try RemovalPatch(box: RemovalPatch.Box(x: 0, y: 0, width: 64, height: 64), width: 64, height: 64,
                                         rgb: [Float16](repeating: 0.8, count: 64 * 64 * 3),
                                         objectAlpha: [UInt8](repeating: 255, count: 64 * 64),
                                         effectsAlpha: [UInt8](repeating: 255, count: 64 * 64))
            let patchRef = try PatchStore(library: fixture.library).store(patch)
            let removal = Removal(patch: patchRef)
            let withRemoval = try ManualAdjustments(exposureEV: 0.75).settingRemovals([removal])
            model.manualEdits[merged.url] = ManualEdit(adjustments: withRemoval, baseline: baseline)
            let sameBaseLook = try #require(model.mergeLook(base: merged.baseURL))
            #expect(sameBaseLook.settings.manual.adjustments.removals == [removal])
            let changedBaseLook = try #require(model.mergeLook(base: merged.rawURLs[0]))
            #expect(changedBaseLook.settings.manual.adjustments.removals.isEmpty)

            // Rendering with patches applies the removal without mutating the input decode; rendering without patches omits it.
            let gpu = try GPU()
            let tex = try gpu.makeTexture(width: 64, height: 64)
            var inputPixels = [Float16](repeating: 1, count: 64 * 64 * 4)
            for i in stride(from: 0, to: inputPixels.count, by: 4) {
                inputPixels[i] = 0.05; inputPixels[i + 1] = 0.05; inputPixels[i + 2] = 0.05
            }
            inputPixels.withUnsafeBytes {
                tex.replace(region: MTLRegionMake2D(0, 0, 64, 64), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: 64 * 8)
            }
            let decode = LinearFrame(image: PooledTexture(unpooled: tex), decoderVersion: "test", scale: 1)
            let patchedImage = try FilmPreviews.film(of: decode, stock: sameBaseLook.stock, settings: sameBaseLook.settings,
                                                     space: sameBaseLook.space, maxPixelSize: 64, gpu: gpu,
                                                     patches: PatchStore(library: fixture.library).source())
            let unpatchedImage = try FilmPreviews.film(of: decode, stock: sameBaseLook.stock, settings: sameBaseLook.settings,
                                                       space: sameBaseLook.space, maxPixelSize: 64, gpu: gpu, patches: nil)
            func firstPixel(_ image: CGImage) -> [UInt8] {
                var bytes = [UInt8](repeating: 0, count: 4)
                let ctx = CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                return bytes
            }
            #expect(firstPixel(patchedImage)[0] > firstPixel(unpatchedImage)[0] + 20)
            #expect(ExposureAnalyzer.pixels(of: decode.texture) == inputPixels)
            model.endMerge()
        }
    }

    /// Merging refuses a plan whose replaced frame has unsaved adjustments held back by a missing mask seed or removal
    /// patch (`maskSeedUnsaved`), keeping the roll's frames and unsaved session edits intact.
    @Test func mergingRefusesFramesWithUnsavedMissingAssetAdjustments() async throws {
        try await Auto.withRoll { fixture in
            try MergeRollTests.writeBrackets(fixture)
            let model = fixture.model(), gate = MeasurementGate()
            try await Auto.open(fixture, in: model, through: gate)
            defer { Auto.close(model, gate) }
            await model.merging.declinedRead?.value
            let frames = try #require(model.roll?.frames)
            let bracket = Array(frames.prefix(3))
            let device = try #require(MTLCreateSystemDefaultDevice())
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 4, height: 4, mipmapped: false)
            desc.usage = [.shaderRead]
            let preview = LinearFrame(image: PooledTexture(unpooled: try #require(device.makeTexture(descriptor: desc))),
                                      decoderVersion: "test", scale: 1)
            let digests = SourceDigests(settle: 0)
            let verified = Dictionary(uniqueKeysWithValues: try bracket.map { ($0.url, try digests.digest(of: $0.url)) })
            let docMembers = bracket.enumerated().map { idx, frame in
                MergeDocument.Member(fileName: frame.url.lastPathComponent, byteCount: Int64(verified[frame.url]!.source.size),
                                     captureDate: frame.info.captureDate, sha256: verified[frame.url]!.sha256,
                                     exposureStops: Double(idx - 1) * 2)
            }
            let doc = MergeDocument(law: BracketMerge.lawVersion, registration: BracketRegistration.version, base: 1, members: docMembers)
            let docURL = MergeDocument.url(firstMember: bracket[0].url)
            let merged = Frame(id: 0, url: docURL, info: bracket[1].info,
                               merge: Frame.Merge(document: doc, members: bracket.map { .init(url: $0.url, info: $0.info) }))
            let session = MergePlanner.Session(members: bracket, verified: verified,
                                               decodes: Dictionary(uniqueKeysWithValues: bracket.map { ($0.url, preview) }),
                                               exposures: Dictionary(uniqueKeysWithValues: bracket.enumerated().map { ($0.element.url, Double($0.offset - 1) * 2) }),
                                               fitBase: bracket[1].url, fits: [:], failures: [:], id: doc.id, editing: nil)
            let plan = MergePlanner.Plan(document: doc, documentURL: docURL, members: bracket, frame: merged, status: .linedUp,
                                         leftOut: [], preview: preview, moved: nil, movedRegions: 0, ceilingStops: 4, editing: nil,
                                         session: session)

            // Mark a bracket member with an unsaved edit referencing a missing mask seed.
            let missing = bracket[0]
            let stock = try #require(model.currentStock)
            let baseline = AutomaticBaseline(sourceSHA256: verified[missing.url]!.sha256, stockID: stock.id,
                                             stockDigest: model.stockDigests[model.stockIndex], controls: model.controls(for: missing),
                                             aim: PrintAim(), analysisVersion: ExposureAnalysis.currentVersion,
                                             baseRender: Recipe.Render(settings: model.settings(for: missing, stock: model.stockIndex), grain: .off))
            let missingRaster = try RasterRef(id: RasterID(hex: String(repeating: "ab", count: 32))!, width: 32, height: 32)
            let maskFrame = try MaskFrame(orientation: 1, width: 32, height: 32, decoder: .raw9, lensCorrection: false)
            let mask = Mask(components: [MaskComponent(shape: .smart(SmartSelection(kind: .sky, raster: missingRaster, frame: maskFrame)))],
                            adjustments: try ManualAdjustments(exposureEV: 0.5))
            let unsaved = ManualEdit(adjustments: try ManualAdjustments(exposureEV: 0.75, masks: try MaskSet(masks: [mask])),
                                     baseline: baseline)
            model.manualLoaded.insert(missing.url)
            model.manualEdits[missing.url] = unsaved
            model.maskSeedUnsaved.insert(missing.url)

            let wrote = MergeStop()
            model.merging.write = { _, _ in wrote.stop(); throw WriteFailed() }
            model.beginMerge(bracket)
            let dialog = try #require(model.mergeDialog)
            dialog.work?.cancel()
            dialog.rows[0].plan = plan
            dialog.rows[0].phase = .planned
            dialog.rows[0].refusal = nil

            model.confirmMerge()
            await model.frameMoveTask?.value

            #expect(!wrote.isStopped)
            #expect(!FileManager.default.fileExists(atPath: docURL.path))
            #expect(model.clipboardNotice?.kind == .failed)
            #expect(model.clipboardNotice?.text.contains("missing mask seed or removal patch") == true)
            #expect(model.roll?.frames.map(\.name).prefix(3) == ["DSC01", "DSC02", "DSC03"])
            #expect(model.manualEdits[missing.url] == unsaved)
            #expect(model.maskSeedUnsaved.contains(missing.url))
        }
    }

    // MARK: Words

    @Test func theDialogsWordsAndItsNotices() throws {
        #expect(MergeWords.apart([-2, 0, 2]) == "4 stops apart")
        #expect(MergeWords.apart([0, 1]) == "1 stop apart")
        #expect(MergeWords.apart([0, 2.74]) == "2.7 stops apart")
        #expect(RollModel.stopsText(-1.98) == "\u{2212}2 EV" && RollModel.stopsText(0.04) == "0 EV")
        // Portrait brackets cap the initial picture height with intermediate steps instead of collapsing to the minimum.
        let landscape = MergeDialogLayer.pictureHeights(portrait: false)
        let portrait = MergeDialogLayer.pictureHeights(portrait: true)
        #expect(landscape.first == .some(nil))
        #expect(portrait.compactMap { $0 } == [380, 300, 220])
        #expect(portrait.compactMap { $0 }.allSatisfy { $0 > MergeDialogLayer.minimumPictureHeight })
        // Edit Merge's Done writes nothing for the same base and the same frames, whatever the exposures measured again.
        let member = { (name: String, stops: Double, included: Bool) in
            MergeDocument.Member(fileName: name, byteCount: 1, captureDate: nil, sha256: "0", exposureStops: stops, isIncluded: included)
        }
        let document = MergeDocument(law: 1, registration: 1, base: 1,
                                     members: [member("A.ARW", -2, true), member("B.ARW", 0, true), member("C.ARW", 2, true)])
        var again = MergeDocument(law: 1, registration: 1, base: 1,
                                  members: [member("A.ARW", -2.01, true), member("B.ARW", 0, true), member("C.ARW", 1.99, true)])
        #expect(RollModel.sameMerge(document, again))
        again.members[2].isIncluded = false
        #expect(!RollModel.sameMerge(document, again))
        again.members[2].isIncluded = true
        again.base = 0
        #expect(!RollModel.sameMerge(document, again))
    }
}

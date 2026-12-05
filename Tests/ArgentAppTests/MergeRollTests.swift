import ArgentCore
import Foundation
import Testing
@testable import ArgentApp
@testable import ArgentRoll

/// The roll's side of merged frames (docs/bracket-merge-plan.md, 4.1 to 4.4 and 5.6): the brackets the roll's headers show,
/// whether frames can be merged and why not, frames arriving without the roll being read again (`replaceFrames`), Separate
/// Frames, the notices and what the title strip and Adjust say of a merged frame.
@MainActor @Suite(.serialized) struct MergeRollTests {
    typealias Auto = AutoDecisionStateTests

    // MARK: Fixtures

    /// Frames 0 to 2 written again as a bracket shot a second apart at ISO 100, 400 and 1600, two stops each, and frames 5
    /// to 7 as another at 400, 100 and 1600, the darker frame second, as a camera may shoot one.
    static func writeBrackets(_ fixture: Auto.Fixture) throws {
        for (index, iso) in [(0, 100), (1, 400), (2, 1600)] {
            try writeSequenceHeader(fixture.raw(index), captured: "2026:10:21 10:00:0\(index)", iso: iso, tail: Data(UUID().uuidString.utf8))
        }
        for (index, iso) in [(5, 400), (6, 100), (7, 1600)] {
            try writeSequenceHeader(fixture.raw(index), captured: "2026:10:21 10:10:5\(index - 5)", iso: iso, tail: Data(UUID().uuidString.utf8))
        }
    }

    /// The roll's first three raws merged, the second the base, and the roll opened in `model` through `gate`, the merged
    /// frame measured as its base would be.
    static func openMerged(_ fixture: Auto.Fixture, in model: RollModel, through gate: MeasurementGate) async throws -> (Frame, URL) {
        let document = try writeMergeDocument((0..<3).map(fixture.raw), base: 1)
        gate.analyses[document.lastPathComponent] = Auto.analysis(1)
        try await Auto.open(fixture, in: model, through: gate)
        await model.merging.declinedRead?.value
        let merged = try #require(model.roll?.frames.first { $0.isMerged })
        return (merged, document)
    }

    /// A Trash of the test's own, beside the roll, for Separate Frames' document.
    static func trashing(into trash: URL) -> @Sendable (URL) -> FrameFiles.Outcome {
        { url in
            FrameFiles.separate(url) { file in
                try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
                let destination = trash.appendingPathComponent(file.lastPathComponent)
                try FileManager.default.moveItem(at: file, to: destination)
                return destination
            }
        }
    }

    static func names(_ frames: [Frame]?) -> [String] { (frames ?? []).map(\.name) }

    // MARK: The roll's brackets

    @Test func theRollsBracketsAreFoundFromHeadersAndMarkedWhileAllTheirFramesShow() async throws {
        try await Auto.withRoll { fixture in
            try Self.writeBrackets(fixture)
            let model = fixture.model(), gate = MeasurementGate()
            try await Auto.open(fixture, in: model, through: gate)
            defer { Auto.close(model, gate) }
            await model.merging.declinedRead?.value
            let frames = try #require(model.roll?.frames)
            let brackets = model.rollBrackets
            #expect(brackets.map(\.names) == [["DSC01.ARW", "DSC02.ARW", "DSC03.ARW"], ["DSC06.ARW", "DSC07.ARW", "DSC08.ARW"]])
            // The base is the middle exposure; the stops are each frame's over it, in capture order.
            #expect(brackets.map { $0.base.lastPathComponent } == ["DSC02.ARW", "DSC06.ARW"])
            #expect(brackets.map { $0.stops.map { ($0 * 100).rounded() / 100 } } == [[-2, 0, 2], [0, -2, 2]])

            // A square bracket at the first well's leading edge and the last's trailing edge; the frames between are in it.
            let marks = model.bracketMarks { _ in true }
            #expect(marks[frames[0].url] == SheetBracketMark(leading: true, trailing: false, count: 3))
            #expect(marks[frames[1].url] == SheetBracketMark(count: 3))
            #expect(marks[frames[2].url] == SheetBracketMark(leading: false, trailing: true, count: 3))
            #expect(marks[frames[3].url] == nil && marks[frames[4].url] == nil)
            #expect(marks[frames[5].url]?.leading == true && marks[frames[7].url]?.trailing == true)
            // A filter that shows part of a bracket leaves it unmarked.
            let shown = Set([0, 1, 5, 6, 7].map { frames[$0].url })
            let filtered = model.bracketMarks { shown.contains($0) }
            #expect(filtered[frames[0].url] == nil && filtered[frames[1].url] == nil && filtered[frames[5].url]?.leading == true)

            // The notice counts them and the frames they hold, on the sheet and not in the frame view.
            let notice = try #require(model.bracketNotice)
            #expect(notice.line == "2 brackets in this roll" && notice.frames == "6 frames")
            model.openFrame()
            #expect(model.bracketNotice == nil)
            model.closeFrame()
            // Merge… asks for the merge dialog on every bracket, and the notice gives way to it.
            model.beginMergeBrackets()
            #expect(model.mergeSession == .brackets(brackets) && model.bracketNotice == nil)
            #expect(model.mergeBracketsRefusal == "A merge is open")
            model.endMerge()
            #expect(model.mergeSession == nil && model.bracketNotice != nil)
        }
    }

    /// A merged frame ends a run: frames either side of it are found apart. Measured for a roll of 10,000 frames.
    @Test func aMergedFrameEndsARunAndTenThousandFramesAreFoundAtOnce() throws {
        func frame(_ name: String, _ second: Double, iso: Int) -> Frame {
            Frame(id: 0, url: URL(fileURLWithPath: "/Rolls/Kyoto/\(name).ARW"),
                  info: ARWFrameInfo(model: "ILCE-7M4", captureDate: Date(timeIntervalSince1970: 1_800_000_000 + second),
                                     exposureTime: 1.0 / 250, fNumber: 8, iso: iso))
        }
        let a = frame("A", 0, iso: 100), b = frame("B", 1, iso: 400), c = frame("C", 2, iso: 1600)
        #expect(RollModel.brackets(in: [a, b, c]).map(\.names) == [["A.ARW", "B.ARW", "C.ARW"]])
        let member = { (frame: Frame) in
            MergeDocument.Member(fileName: frame.url.lastPathComponent, byteCount: 1, captureDate: frame.info.captureDate, sha256: "0",
                                 exposureStops: 0)
        }
        let earlier = [frame("X", -2, iso: 100), frame("Y", -1, iso: 400)]
        let document = MergeDocument(law: 1, registration: 1, base: 0, members: earlier.map(member))
        let merged = Frame(id: 0, url: URL(fileURLWithPath: "/Rolls/Kyoto/X-merged.argentmerge"), info: earlier[0].info,
                           merge: Frame.Merge(document: document, members: earlier.map { Frame.Merge.Member(url: $0.url, info: $0.info) }))
        #expect(RollModel.brackets(in: [a, merged, b, c]).map(\.names) == [["B.ARW", "C.ARW"]])

        // 10,000 frames, a bracket of three every five frames.
        let many = (0..<10_000).map { index in
            frame(String(format: "DSC%05d", index), Double(index / 5) * 60 + Double(index % 5), iso: [100, 400, 1600, 400, 400][index % 5])
        }
        let clock = ContinuousClock()
        var found: [RollBracket] = []
        let elapsed = clock.measure { found = RollModel.brackets(in: many) }
        print("MergeRollTests: brackets of 10,000 frames found in \(elapsed)")
        #expect(found.count == 2_000)
        // A bound that catches a search grown quadratic, not a benchmark: the debug build takes about 15 ms, and the whole
        // suite's load a few times that.
        #expect(elapsed < .milliseconds(500))
    }

    @Test func aCardOpenedWhereItIsHasNoBracketsAndMergesNothing() async throws {
        try await Auto.withRoll { fixture in
            try Self.writeBrackets(fixture)
            let model = fixture.model(), gate = MeasurementGate()
            // As File > Open Card leaves it: a roll whose frames never change (`rollAllowsChangingFrames`).
            model.changeableRoll = (fixture.roll, false, fixture.roll.canonicalPath)
            try await Auto.open(fixture, in: model, through: gate)
            defer { Auto.close(model, gate) }
            await model.merging.declinedRead?.value
            let frames = try #require(model.roll?.frames)
            #expect(model.rollBrackets.isEmpty && model.bracketNotice == nil)
            let card = "Argent never changes a card: import its frames into a roll first"
            #expect(model.mergeRefusal(Array(frames[0..<3])) == card && model.mergeBracketsRefusal == card)
        }
    }

    /// Not now is kept for the roll, at this launch and the next; a bracket of other frames is offered again.
    @Test func notNowIsKeptForTheRollBetweenLaunches() async throws {
        try await Auto.withRoll { fixture in
            try Self.writeBrackets(fixture)
            let model = fixture.model(), gate = MeasurementGate()
            try await Auto.open(fixture, in: model, through: gate)
            await model.merging.declinedRead?.value
            #expect(model.bracketNotice != nil)
            model.declineBrackets()
            #expect(model.bracketNotice == nil)
            await model.merging.declinedRead?.value
            Auto.close(model, gate)

            let again = fixture.model()
            try await Auto.open(fixture, in: again, through: gate)
            defer { Auto.close(again, gate) }
            await again.merging.declinedRead?.value
            #expect(again.rollBrackets.count == 2 && again.bracketNotice == nil)
            // Roll > Merge Brackets… still offers them.
            #expect(again.mergeBracketsRefusal == nil)
            // Kept by the frames' names: another bracket is another answer.
            let store = BracketOfferStore(library: fixture.library)
            #expect(store.declined(for: fixture.roll) == Set(again.rollBrackets.map(\.names)))
            try store.save([["DSC01.ARW", "DSC02.ARW", "DSC03.ARW"]], for: fixture.roll)
            let third = fixture.model()
            try await Auto.open(fixture, in: third, through: gate)
            defer { Auto.close(third, gate) }
            await third.merging.declinedRead?.value
            #expect(third.bracketNotice?.line == "2 brackets in this roll")
        }
    }

    // MARK: Whether frames can be merged

    @Test func framesCanBeMergedByTheHeadersRulesAndARowSaysWhyNot() async throws {
        try await Auto.withRoll { fixture in
            try Self.writeBrackets(fixture)
            let document = try writeMergeDocument([fixture.raw(3), fixture.raw(4)], base: 0)
            let model = fixture.model(), gate = MeasurementGate()
            gate.analyses[document.lastPathComponent] = Auto.analysis(3)
            try await Auto.open(fixture, in: model, through: gate)
            defer { Auto.close(model, gate) }
            let frames = try #require(model.roll?.frames)
            try #require(Self.names(frames) == ["DSC01", "DSC02", "DSC03", "DSC04-merged", "DSC06", "DSC07", "DSC08"])
            let general = "Select frames of one scene at different exposures to merge them"
            #expect(model.mergeRefusal(Array(frames[0..<3])) == nil && model.canMerge(Array(frames[0..<3])))
            #expect(model.mergeRefusal([frames[0], frames[1]]) == nil, "two frames two stops apart")
            #expect(model.mergeRefusal([frames[0]]) == general)
            #expect(model.mergeRefusal([frames[1], frames[4]]) == "Select frames at least a stop apart to merge them")
            #expect(model.mergeRefusal([frames[2], frames[3]]) == "DSC04-merged is a merged frame already")
            #expect(model.mergeRefusal(Array(repeating: frames[0], count: 10)) == "A merged frame takes two to nine frames")
            // Not a frame of this roll.
            let stranger = Frame(id: 1, url: fixture.folder.appendingPathComponent("DSC99.ARW"), info: frames[1].info)
            #expect(model.mergeRefusal([frames[0], stranger]) == general)
            // Another body, or a header without its exposure.
            var other = frames[1].info
            other.model = "ILCE-7C"
            #expect(model.mergeRefusal([frames[0], Frame(id: 1, url: frames[1].url, info: other)])
                    == "Select frames taken with one camera and lens at one focal length")
            var unexposed = frames[1].info
            unexposed.exposureTime = nil
            #expect(model.mergeRefusal([frames[0], Frame(id: 1, url: frames[1].url, info: unexposed)])
                    == "DSC02’s file does not say how it was exposed")
            // Nothing running that frames leaving the roll would wait for.
            model.frameMove = "Moving"
            #expect(model.mergeRefusal(Array(frames[0..<3])) == "Frames are being moved")
            #expect(model.separateRefusal(frames[3]) == "Frames are being moved")
            model.frameMove = nil
            #expect(model.separateRefusal(frames[0]) == "Only a merged frame can be separated")
            #expect(model.editMergeRefusal(frames[0]) == "Only a merged frame can be edited")
            #expect(model.canSeparate(frames[3]) && model.canEditMerge(frames[3]))

            // Each asks for the merge dialog, which the roll's side leaves to it.
            model.beginMerge([frames[1], frames[4]])
            #expect(model.mergeSession == nil)
            model.beginMerge(Array(frames[0..<3]))
            #expect(model.mergeSession == .frames(frames[0..<3].map(\.url)))
            model.endMerge()
            model.beginEditMerge(frames[3])
            #expect(model.mergeSession == .edit(frames[3].url))
            model.endMerge()
        }
    }

    // MARK: Frames arriving

    /// `replaceFrames` leaves the roll as a fresh open would, and the frames that stayed keep what they had: selection, flags,
    /// edits, own Rated at, measurements, Auto's aims and the decision's revision, which Auto admits the arrivals into.
    @Test func framesArriveAsAFreshOpenWouldHaveThemAndTheOthersKeepWhatTheyHad() async throws {
        try await FlagStateTests.withRoll { fixture in
            // DSC01 was flagged before it was merged: its entry waits with the roll's flags.
            let flagStore = FlagStore(library: fixture.library)
            let first = FlagRecord.Entry(fileName: "DSC01.ARW", byteCount: RecipeStore.byteCount(of: fixture.raw(0)),
                                         captureDate: try ARWFrameInfo.read(from: fixture.raw(0)).captureDate)
            try flagStore.save(FlagRecord(frames: [first]), for: fixture.roll)
            let model = fixture.model(), gate = MeasurementGate()
            let (merged, document) = try await Self.openMerged(fixture, in: model, through: gate)
            defer { Auto.close(model, gate) }
            let before = try #require(model.roll?.frames)
            try #require(Self.names(before) == ["DSC01-merged", "DSC04", "DSC05", "DSC06", "DSC07", "DSC08"])
            gate.openAll(before)
            let survivor = before[1], other = before[2]
            #expect(!model.isFlagged(merged) && model.otherFlags.contains(first))

            // What the frames have before. The edit is pinned to its raw as it is, so it can be saved.
            model.setFlag(true, for: merged)
            model.setFlag(true, for: survivor)
            await model.flagSave?.value
            let mergedEntry = try #require(model.flagged[merged.url])
            var edit = FrameMenuTests.edit(try ManualAdjustments(exposureEV: 0.5))
            edit.baseline.sourceSHA256 = try SourceDigests.read(survivor.url).sha256
            model.manualEdits[survivor.url] = edit
            model.overrides[other.url] = FrameControls(ratedAt: .oneStopOver)
            model.select(survivor)
            model.select(other, .toggle)
            // Auto's decision with those, which the frames that stay keep.
            let decision = try #require(await model.settledDecision())
            let aims = model.printAims, analyses = before.dropFirst().map { model.analysis(for: $0) }
            let sizes: Set<Int> = [168]
            model.cellPixelSizes = sizes

            // As Separate Frames leaves the folder: the document gone, the members where they were.
            try FileManager.default.removeItem(at: document)
            let members = try #require(merged.merge).members.map { Frame(id: 0, url: $0.url, info: $0.info) }
            let arrived = await model.replaceFrames([merged.url], with: members)

            let frames = try #require(model.roll?.frames)
            // In capture order, numbered again from 0.
            #expect(Self.names(frames) == ["DSC01", "DSC02", "DSC03", "DSC04", "DSC05", "DSC06", "DSC07", "DSC08"])
            #expect(frames.map(\.id) == Array(0..<8) && Self.names(arrived) == ["DSC01", "DSC02", "DSC03"])
            #expect(frames.allSatisfy { !$0.isMerged })
            // The selection: the same frames round the same lead.
            #expect(model.selectedFrame?.name == "DSC05" && Set(model.selectedFrames.map(\.name)) == ["DSC04", "DSC05"])
            // Flags: the survivor's stays; DSC01's comes back from the roll's kept entries; the merged frame's is kept with
            // them, as a fresh open keeps an entry no frame matches.
            #expect(model.isFlagged(frames[3]) && model.isFlagged(frames[0]) && !model.isFlagged(frames[1]))
            #expect(model.otherFlags.contains(mergedEntry) && !model.otherFlags.contains(first))
            // Edits, own Rated at and measurements stay; the cells' sizes too, which a fresh open forgets with its caches.
            #expect(model.manualEdits[survivor.url] == edit && model.overrides[other.url] == FrameControls(ratedAt: .oneStopOver))
            #expect(frames[3...].map { model.analysis(for: $0) } == analyses && model.cellPixelSizes == sizes)
            // Auto: the frames that stayed keep their decided aims and the decision its revision; the roll is balancing
            // until the arrivals are measured, so a develop waits for them.
            #expect(!model.isBalanced && model.isBalancing && model.autoDecision?.revision == decision.revision)
            #expect(frames[3...].allSatisfy { model.printAims[$0.url] == aims[$0.url] })
            #expect(frames[..<3].allSatisfy { model.printAims[$0.url] == nil && model.analysis(for: $0) == nil })
            // Each arrival's header and files are known, so the watcher sees nothing changed; the document is watched no more.
            #expect(arrived.allSatisfy { model.sourceStamp(for: $0) == SourceStamp.of($0.url) })
            #expect(!model.forgetChangedSources())
            // The library counts the roll's frames again.
            if let entry = model.bookmarks.roll(atPath: fixture.roll.path) {
                #expect(entry.frameCount == 8 && entry.shownFrameCount == nil)
            }
            // Their recipes were read into the session: none yet, and nothing saved over them.
            await model.merging.arrivalRestore?.value
            #expect(arrived.allSatisfy { model.manualLoaded.contains($0.url) && model.manualEdits[$0.url] == nil })

            // A fresh open finds the same frames, flags and own settings.
            await model.flagSave?.value
            try await model.flushManualSaves()
            let again = fixture.model(), againGate = MeasurementGate()
            _ = try await FlagStateTests.open(fixture, in: again, through: againGate)
            #expect(Self.names(again.roll?.frames) == Self.names(frames))
            #expect(Set(again.flagged.values.map(\.fileName)) == Set(model.flagged.values.map(\.fileName)))
            #expect(again.otherFlags.map(\.fileName) == model.otherFlags.map(\.fileName))
            #expect(again.overrides.mapKeys(\.lastPathComponent) == model.overrides.mapKeys(\.lastPathComponent))
            Auto.close(again, againGate)

            // Auto admits the arrivals into its decision once they are measured, each at its own aim, and the frames that
            // stayed keep theirs and the decision its revision: a settled roll is not balanced again by frames arriving
            // (docs/bracket-merge-plan.md, 3.4).
            gate.openAll(arrived)
            let next = try #require(await model.settledDecision())
            #expect(next.aims.count == 8 && next.revision == decision.revision)
            #expect(frames[3...].allSatisfy { next.aims[$0.url] == aims[$0.url] })
        }
    }

    /// A frame chosen leads; an arrival already in the roll and staying is not a second frame; one that leaves and comes back,
    /// as Edit Merge… brings a merged frame back, is read again.
    @Test func replaceFramesSelectsTheFrameAskedForAndKeepsOneFrameAFile() async throws {
        try await Auto.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            let (merged, _) = try await Self.openMerged(fixture, in: model, through: gate)
            defer { Auto.close(model, gate) }
            let frames = try #require(model.roll?.frames)
            #expect(await model.replaceFrames([], with: [frames[2]]).isEmpty)
            #expect(Self.names(model.roll?.frames) == Self.names(frames))
            model.manualErrors[merged.url] = "kept"
            let back = await model.replaceFrames([merged.url], with: [merged], selecting: merged.url)
            #expect(Self.names(back) == ["DSC01-merged"] && Self.names(model.roll?.frames) == Self.names(frames))
            #expect(model.selectedFrame?.url == merged.url && model.manualErrors[merged.url] == nil)
            #expect(model.sourceStamp(for: back[0]) != nil)
        }
    }

    // MARK: Separate Frames

    @Test func separateFramesTrashesTheDocumentAndTheMembersAreFramesAgain() async throws {
        try await Auto.withRoll { fixture in
            try Self.writeBrackets(fixture)
            let model = fixture.model(), gate = MeasurementGate()
            let (merged, document) = try await Self.openMerged(fixture, in: model, through: gate)
            defer { Auto.close(model, gate) }
            let trash = fixture.folder.appendingPathComponent("Trash")
            model.merging.separateFile = Self.trashing(into: trash)
            let raws = (0..<8).map { (fixture.raw($0), SourceStamp.of(fixture.raw($0))) }
            #expect(model.rollBrackets.map(\.names) == [["DSC06.ARW", "DSC07.ARW", "DSC08.ARW"]])

            model.select(merged)
            model.noteMergeFacts()
            #expect(model.menuState.merge.isMergedSelected && model.menuState.merge.canSeparate)
            model.separateFrames(merged)
            #expect(model.clipboardNotice?.text == "Separating DSC01-merged…" && !model.canSeparate(merged))
            await model.frameMoveTask?.value

            #expect(model.clipboardNotice?.text == "DSC01-merged separated into 3 frames")
            #expect(model.clipboardNotice?.kind == .done(symbol: "rectangle.stack"))
            #expect(Self.names(model.roll?.frames) == ["DSC01", "DSC02", "DSC03", "DSC04", "DSC05", "DSC06", "DSC07", "DSC08"])
            // On the base.
            #expect(model.selectedFrame?.name == "DSC02" && model.selected.count == 1)
            // The document is in the Trash; no RAW file moved or changed.
            #expect(!FileManager.default.fileExists(atPath: document.path))
            #expect(FileManager.default.fileExists(atPath: trash.appendingPathComponent(document.lastPathComponent).path))
            #expect(raws.allSatisfy { SourceStamp.of($0.0) == $0.1 })
            // Its frames are a bracket again, but separating them answered its offer: the other bracket is still offered.
            #expect(model.rollBrackets.count == 2 && model.merging.declined?.contains(["DSC01.ARW", "DSC02.ARW", "DSC03.ARW"]) == true)
            #expect(model.bracketNotice?.line == "2 brackets in this roll")
        }
    }

    @Test func separateFramesFromTheFrameViewComesBackOnTheBaseAndAFailureNamesTheFrame() async throws {
        try await Auto.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            let (merged, document) = try await Self.openMerged(fixture, in: model, through: gate)
            defer { Auto.close(model, gate) }
            // A failure names the frame, and nothing changes.
            model.merging.separateFile = { _ in .failed("The volume is read-only") }
            model.select(merged)
            model.separateFrames(merged)
            await model.frameMoveTask?.value
            #expect(model.clipboardNotice?.text == "DSC01-merged stays merged: The volume is read-only")
            #expect(model.clipboardNotice?.kind == .failed && model.roll?.frames.first?.isMerged == true)
            #expect(FileManager.default.fileExists(atPath: document.path))

            // From the frame view: it gives way to the sheet, and comes back on the base.
            model.merging.separateFile = Self.trashing(into: fixture.folder.appendingPathComponent("Trash"))
            model.openFrame()
            #expect(model.isFrameOpen && model.canSeparate(merged))
            PhotographMenu.photograph(merged, at: .zero, model: model).entry("frame.separate")?.choose()
            #expect(!model.isFrameOpen)
            await model.frameMoveTask?.value
            #expect(model.isFrameOpen && model.selectedFrame?.name == "DSC02" && model.frameMove == nil)
            #expect(model.clipboardNotice?.text == "DSC01-merged separated into 3 frames")
        }
    }

    // MARK: Menus

    /// Every row of the plan's table (4.2) on each surface, in order, with its key and its help when it cannot act.
    @Test func aMergedFramesMenusHaveEditMergeAndSeparateFrames() async throws {
        try await Auto.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            let (merged, _) = try await Self.openMerged(fixture, in: model, through: gate)
            defer { Auto.close(model, gate) }
            let rows = ["Open Frame", "Flag", "—", "Copy Adjustments", "Paste Adjustments", "Paste Only", "Save Look as Preset…",
                        "Bake Frame as Stock…", "Look Presets…", "Paste to All Frames", "—", "Edit Merge…", "Separate Frames", "—",
                        "Reset", "—", "Develop This Frame…", "Show RAW Files in Finder", "Show Developed File in Finder"]
            #expect(FrameMenu.entries(for: merged, on: .sheet, model: model).titles == rows + FrameMenuTests.rollRows)
            #expect(FrameMenu.entries(for: merged, on: .filmstrip, model: model).titles == Array(rows.dropFirst()))
            #expect(PhotographMenu.photograph(merged, at: .zero, model: model).titles
                    == ["Flag", "—", "Copy Adjustments", "Paste Adjustments", "Paste Only", "Save Look as Preset…", "Bake Frame as Stock…",
                        "Look Presets…", "—", "Edit Merge…", "Separate Frames", "—", "Split Compare", "Zoom to Fit", "Actual Size", "—",
                        "New Mask", "—", "Reset", "—", "Develop This Frame…", "Show RAW Files in Finder", "Show Developed File in Finder"])
            // An ordinary frame's are as they were.
            let ordinary = try #require(model.roll?.frames[1])
            #expect(FrameMenu.entries(for: ordinary, on: .sheet, model: model).titles == FrameMenuTests.sheetRows + FrameMenuTests.rollRows)

            // Each does what its menu bar item does; one that cannot act says why.
            let menu = FrameMenu.entries(for: merged, on: .sheet, model: model)
            #expect(menu.entry("frame.editMerge")?.isEnabled == true && menu.entry("frame.editMerge")?.help == nil)
            menu.entry("frame.editMerge")?.choose()
            #expect(model.mergeSession == .edit(merged.url))
            let open = FrameMenu.entries(for: merged, on: .sheet, model: model)
            #expect(open.entry("frame.separate")?.isEnabled == false && open.entry("frame.separate")?.help == "A merge is open")
            model.endMerge()
            var revealed: [[String]] = []
            let reveal = FinderReveal.show
            FinderReveal.show = { revealed.append($0.map(\.lastPathComponent)) }
            defer { FinderReveal.show = reveal }
            menu.entry("frame.showRAW")?.choose()
            #expect(revealed == [["DSC01.ARW", "DSC02.ARW", "DSC03.ARW"]])

            // The menu bar: Show RAW Files in Finder, Edit Merge… and Separate Frames for the merged frame selected.
            model.select(merged)
            model.noteMergeFacts()
            var facts = model.menuState.merge
            #expect(facts.isMergedSelected && facts.canEditMerge && facts.canSeparate
                    && facts.editMergeHelp == nil && facts.separateHelp == nil && facts.mergedHelp == nil)
            #expect(!facts.canMergeSelection && facts.mergeSelectionHelp == "Select frames of one scene at different exposures to merge them")
            #expect(!facts.canMergeBrackets && facts.mergeBracketsHelp == "No brackets were found in this roll")
            model.select(ordinary)
            model.noteMergeFacts()
            facts = model.menuState.merge
            #expect(!facts.isMergedSelected && !facts.canEditMerge && !facts.canSeparate
                    && facts.editMergeHelp == "Select a merged frame" && facts.separateHelp == "Select a merged frame"
                    && facts.mergedHelp == "Select a merged frame")
        }
    }

    @Test func disabledEditMergeAndSeparateSayTheirOwnVerbDuringDevelopAndImport() async throws {
        try await Auto.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            let (merged, _) = try await Self.openMerged(fixture, in: model, through: gate)
            defer { Auto.close(model, gate) }
            model.select(merged)

            model.developPhase = .developing(DevelopProgress(total: 1))
            model.noteMergeFacts()
            var facts = model.menuState.merge
            #expect(!facts.canEditMerge && facts.editMergeHelp == "Frames can be merged when the develop is done")
            #expect(!facts.canSeparate && facts.separateHelp == "Frames can be separated when the develop is done")

            model.developPhase = .idle
            model.isRecordingImport = true
            model.noteMergeFacts()
            facts = model.menuState.merge
            #expect(!facts.canEditMerge && facts.editMergeHelp == "Frames can be merged when the import is done")
            #expect(!facts.canSeparate && facts.separateHelp == "Frames can be separated when the import is done")
            model.isRecordingImport = false
        }
    }

    @Test func mergeDialogTearsDownAcrossRollWorkspaceFrameAndQuitTransitions() async throws {
        try await Auto.withRoll { fixture in
            try Self.writeBrackets(fixture)
            let mergedDocument = try writeMergeDocument([fixture.raw(3), fixture.raw(4)], base: 0)
            let model = fixture.model(), gate = MeasurementGate()
            gate.analyses[mergedDocument.lastPathComponent] = Auto.analysis(3)
            try await Auto.open(fixture, in: model, through: gate)
            defer { Auto.close(model, gate) }
            await model.merging.declinedRead?.value
            let frames = try #require(model.roll?.frames)
            let merged = try #require(frames.first { $0.isMerged })

            @MainActor func openBrackets() throws -> MergeDialog {
                model.beginMergeBrackets()
                let dialog = try #require(model.mergeDialog)
                #expect(model.mergeSession != nil && model.isSheetShown && model.agentBusyReason == .dialog)
                return dialog
            }
            @MainActor func expectClosed(_ dialog: MergeDialog) {
                #expect(model.mergeSession == nil && model.mergeDialog == nil && dialog.stop.isStopped)
            }

            // Switching pages closes the merge dialog.
            var dialog = try openBrackets()
            model.showWorkspacePage(.settings)
            expectClosed(dialog)
            #expect(!model.isSheetShown)

            model.showWorkspacePage(.roll)
            dialog = try openBrackets()
            model.showDevelopPage()
            expectClosed(dialog)
            model.closeDevelopPage()

            // Opening and closing the frame view close the merge dialog.
            dialog = try openBrackets()
            model.openFrame()
            expectClosed(dialog)
            model.select(merged)
            model.beginEditMerge(merged)
            dialog = try #require(model.mergeDialog)
            model.closeFrame()
            expectClosed(dialog)

            // Modal sheets close the merge dialog.
            dialog = try openBrackets()
            model.showOnboarding()
            expectClosed(dialog)
            model.onboarding.complete()

            dialog = try openBrackets()
            model.showMaskModels()
            expectClosed(dialog)
            model.maskModels.close()

            dialog = try openBrackets()
            model.showRemoveModel()
            expectClosed(dialog)
            model.removeModel.close()

            // Dropping frames closes the merge dialog.
            dialog = try openBrackets()
            model.dropFrames([merged.url])
            expectClosed(dialog)

            // Opening another roll closes the dialog and clears per-roll merge state.
            let secondRoll = fixture.folder.appendingPathComponent("RollB", isDirectory: true)
            try FileManager.default.createDirectory(at: secondRoll, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: fixture.raw(4), to: secondRoll.appendingPathComponent("DSC05.ARW"))
            dialog = try openBrackets()
            model.merging.offer = MergeNoticeOffer(notice: ClipboardNotice(kind: .working, text: "Merging"), stopsMerge: true)
            await model.open(secondRoll)
            if let restoration = model.manualRestoreTask { await restoration.value }
            await model.merging.declinedRead?.value
            expectClosed(dialog)
            #expect(model.merging.arriving.isEmpty && model.merging.offer == nil)

            // Re-open the first roll, then verify finishWritesForQuit tears down the dialog and flushes declined brackets.
            await model.open(fixture.roll)
            if let restoration = model.manualRestoreTask { await restoration.value }
            await model.merging.declinedRead?.value
            dialog = try openBrackets()
            model.declineBrackets()
            await model.finishWritesForQuit()
            expectClosed(dialog)
            let store = BracketOfferStore(library: fixture.library)
            #expect(store.declined(for: fixture.roll) == Set(model.rollBrackets.map(\.names)))
        }
    }

    @Test func declineBracketsBeforeInitialReadCompletesPreservesSavedAnswers() async throws {
        try await Auto.withRoll { fixture in
            try Self.writeBrackets(fixture)
            let store = BracketOfferStore(library: fixture.library)
            let earlier = ["DSC90.ARW", "DSC91.ARW"]
            try store.save([earlier], for: fixture.roll)

            let model = fixture.model(), gate = MeasurementGate()
            model.measureFrame = gate.measure
            await model.open(fixture.roll)
            defer { Auto.close(model, gate) }
            // Right after open installs the roll, the async disk read has not delivered `merging.declined` yet.
            #expect(model.merging.declined == nil)
            model.declineBrackets()
            #expect(model.bracketNotice == nil)
            await model.merging.declinedRead?.value

            let expected = Set([earlier] + model.rollBrackets.map(\.names))
            #expect(store.declined(for: fixture.roll) == expected)
            #expect(model.merging.declined == expected)
        }
    }

    @Test func theMenuOfSeveralFramesMergesThemWithItsKey() async throws {
        try await Auto.withRoll { fixture in
            try Self.writeBrackets(fixture)
            let model = fixture.model(), gate = MeasurementGate()
            try await Auto.open(fixture, in: model, through: gate)
            defer { Auto.close(model, gate) }
            let frames = try #require(model.roll?.frames)
            model.select(frames[0])
            model.select(frames[2], .range)
            let menu = FrameMenu.entries(for: model.selectedFrames, on: .sheet, model: model)
            #expect(menu.titles == ["Flag 3 Frames", "—", "Paste Adjustments to 3 Frames", "Paste Only", "—",
                                    "Match Scene Color", "Merge 3 Frames…", "—",
                                    "Develop 3 Frames…", "Show RAWs in Finder", "Show Developed Files in Finder", "—",
                                    "Move to Roll", "Remove from Roll…"])
            let row = try #require(menu.entry("frames.merge"))
            #expect(row.chord?.symbols == "⇧⌘M" && row.isEnabled && row.help == nil)
            // The menu bar's Frame > Merge Selected Frames… is the same.
            model.noteMergeFacts()
            #expect(model.menuState.merge.canMergeSelection && model.menuState.merge.canMergeBrackets)
            row.choose()
            #expect(model.mergeSession == .frames(frames[0..<3].map(\.url)))
            model.endMerge()

            // Frames of one exposure: disabled, and its help says why.
            model.select(frames[3])
            model.select(frames[4], .toggle)
            let same = FrameMenu.entries(for: model.selectedFrames, on: .sheet, model: model).entry("frames.merge")
            #expect(same?.isEnabled == false && same?.help == "Select frames at least a stop apart to merge them")
            model.noteMergeFacts()
            #expect(!model.menuState.merge.canMergeSelection
                    && model.menuState.merge.mergeSelectionHelp == "Select frames at least a stop apart to merge them")
            // The sheet's ground: Merge Brackets…, enabled with brackets found.
            let ground = SheetMenu.ground(model: model).entry("sheet.mergeBrackets")
            #expect(ground?.isEnabled == true && ground?.help == nil)
            ground?.choose()
            #expect(model.mergeSession == .brackets(model.rollBrackets))
            model.endMerge()
        }
    }

    // MARK: What the frame view says

    @Test func theTitleAndAdjustCountAMergedFramesFrames() async throws {
        try await Auto.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            let (merged, _) = try await Self.openMerged(fixture, in: model, through: gate)
            defer { Auto.close(model, gate) }
            model.select(merged)
            model.openFrame()
            #expect(RollHeading.title(model) == "DSC01-merged")
            #expect(RollHeading.subtitle(model).hasPrefix("1 of 6 · 3 frames · "))
            // The title strip's own line, which is what the window shows.
            #expect(WorkspaceTopBar.context(model).subtitle.hasPrefix("1 of 6 · DSC01-merged · 3 frames"))
            #expect(WorkspaceTopBar.context(model).shortSubtitle?.hasPrefix("DSC01-merged · 3 frames") == true)
            let ordinary = try #require(model.roll?.frames[1])
            model.select(ordinary)
            #expect(!RollHeading.subtitle(model).contains("frames"))
            #expect(!WorkspaceTopBar.context(model).subtitle.contains("frames"))
            model.closeFrame()

            // The chip's menu: each frame by name, its exposure and shutter time, the base marked, ticked as the merge takes
            // it in; then Edit Merge… and Separate Frames.
            let rows = MergeMenu.members(of: merged, model: model)
            #expect(rows.titles == ["DSC01 · \u{2212}1 EV · 1/250 s", "DSC02 · 0 EV · 1/250 s · Base", "DSC03 · +1 EV · 1/250 s", "—",
                                    "Edit Merge…", "Separate Frames"])
            #expect(rows.prefix(3).allSatisfy { $0.isOn == true && $0.isEnabled })
            rows.first?.choose()
            #expect(model.mergeSession == .edit(merged.url))
            model.endMerge()
            #expect(RollModel.stopsText(-2) == "\u{2212}2 EV" && RollModel.stopsText(1.333) == "+1.3 EV" && RollModel.stopsText(0.02) == "0 EV")
            #expect(ContactSheet.accessibilityText(merged).hasPrefix("DSC01-merged, merged frame of 3, "))
        }
    }

    // MARK: Notices

    /// Each merged frame the roll could not show is told, with Details, until closed for the session.
    @Test func brokenMergesAreToldEachWithDetails() async throws {
        try await Auto.withRoll { fixture in
            try writeMergeDocument((0..<3).map(fixture.raw), base: 1)
            try FileManager.default.removeItem(at: fixture.raw(2))
            let model = fixture.model(), gate = MeasurementGate()
            try await Auto.open(fixture, in: model, through: gate)
            defer { Auto.close(model, gate) }
            let broken = model.brokenMergeNotices
            #expect(broken.map(\.line) == ["DSC01-merged needs DSC03, which is not in the roll"])
            let details = RollModel.brokenMergeDetails(try #require(broken.first))
            #expect(details.first?.hasPrefix("DSC03.ARW is not beside DSC01-merged.argentmerge in ") == true)
            #expect(details.last == "Until then its frames show as frames of their own. No RAW file was changed.")
            model.dismissBrokenMerge(try #require(broken.first))
            #expect(model.brokenMergeNotices.isEmpty)
            // The roll shows the members there as frames.
            #expect(Self.names(model.roll?.frames).prefix(2) == ["DSC01", "DSC02"])
        }
    }
}

private extension Dictionary {
    func mapKeys<T: Hashable>(_ transform: (Key) -> T) -> [T: Value] {
        Dictionary<T, Value>(uniqueKeysWithValues: map { (transform($0.key), $0.value) })
    }
}

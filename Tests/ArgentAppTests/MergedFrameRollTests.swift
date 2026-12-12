import ArgentCore
import Foundation
import Testing
@testable import ArgentApp
@testable import ArgentRoll

/// Writes the merge document of `raws`, beside them and named for the first, its base `base`, each member as it is now.
@discardableResult
func writeMergeDocument(_ raws: [URL], base: Int) throws -> URL {
    let members = try raws.enumerated().map { index, raw in
        MergeDocument.Member(fileName: raw.lastPathComponent, byteCount: Int64(RecipeStore.byteCount(of: raw)),
                             captureDate: try ARWFrameInfo.read(from: raw).captureDate, sha256: try SourceDigests.read(raw).sha256,
                             exposureStops: Double(index - base))
    }
    let url = MergeDocument.url(firstMember: raws[0])
    try MergeDocument(law: 1, registration: 1, base: base, members: members).write(to: url)
    return url
}

/// A merged frame in the open roll (docs/bracket-merge-plan.md, section 3.5): the watcher sees its members, Show RAW in
/// Finder shows them, Remove from Roll and Move to Roll take them, and the import record knows each by its name.
@MainActor @Suite(.serialized) struct MergedFrameRollTests {
    // MARK: The open roll

    /// The roll's first three raws merged, the second the base: one frame where the second was, stamped by its document.
    private static func openMerged(_ fixture: AutoDecisionStateTests.Fixture, in model: RollModel,
                                   through gate: MeasurementGate) async throws -> (merged: Frame, document: URL) {
        let document = try writeMergeDocument((0..<3).map(fixture.raw), base: 1)
        try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
        let roll = try #require(model.roll)
        try #require(roll.frames.count == AutoDecisionStateTests.names.count - 2 && roll.brokenMerges.isEmpty)
        let merged = try #require(roll.frames.first { $0.isMerged })
        return (merged, document)
    }

    @Test func maskLensUsesTheOrientationOfTheReplacementBase() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            let (original, _) = try await Self.openMerged(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            var info = original.info
            info.orientation = .right
            let stale = original.reading(info)
            try writeMergeDocument(original.rawURLs, base: 2)
            let current = try #require(FrameHeaders.shared.current(stale)?.frame)
            try #require(stale.baseURL != current.baseURL && stale.info.isPortrait != current.info.isPortrait)
            let lens = try #require(model.maskLens(for: stale, settings: .default))
            #expect(lens.extent == MaskPoint(x: 1, y: 2.0 / 3))
            #expect(lens == model.maskLens(for: current, settings: .default))
        }
    }

    @Test func stockSampleSharesTheReplacementBasesDecodeSize() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            let (original, document) = try await Self.openMerged(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            var info = original.info
            info.orientation = .right
            let stale = original.reading(info)
            let layout = FrameLayout(area: CGSize(width: 1200, height: 600), displayScale: 2)
            try #require(layout.pixels(stale) == 1200)
            var request = FilmRequest(frame: stale.url, stock: 0, settings: .init(), space: .sRGB,
                                      pixelSize: 144, source: SourceStamp.of(document))
            try writeMergeDocument(original.rawURLs, base: 2)
            #expect(await request.cellSource(for: stale, sharing: layout) == nil)
            request.source = SourceStamp.of(document)
            let sample = try #require(await request.cellSource(for: stale, sharing: layout))
            #expect(sample.snapshot.frame.baseURL == original.rawURLs[2])
            #expect(sample.frameViewSide == 1800)
        }
    }

    @Test(arguments: [false, true])
    func aFilmWaitingForTheResizeRejectsAChangedDocumentOrMember(changeMember: Bool) async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            let (merged, document) = try await Self.openMerged(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let request = FilmRequest(frame: merged.url, stock: 0, settings: .init(), space: .sRGB,
                                      pixelSize: 300, source: SourceStamp.of(document))
            let cell = try #require(await request.cellSource(for: merged, sharing: nil))
            let shown = model.pictureSource(for: merged)
            try #require(cell.snapshot.isCurrent && shown.isCurrent && shown.matches(cell.snapshot))
            if changeMember {
                try fixture.replace(2)
                #expect(SourceStamp.of(document) == request.source)
            } else {
                try writeMergeDocument(merged.rawURLs, base: 0)
            }
            #expect(!cell.snapshot.isCurrent)
            #expect(!shown.isCurrent)
            try #require(model.forgetChangedSources())
            let refreshed = model.pictureSource(for: try #require(model.roll?.frames.first))
            #expect(refreshed != shown)
            #expect(!refreshed.matches(cell.snapshot))
        }
    }

    @Test(arguments: [false, true])
    func aPendingThumbnailIsDroppedAfterReplacementOrCancellation(cancel: Bool) async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            let (frame, _) = try await Self.openMerged(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let version = model.pictureSource(for: frame), loader = ThumbnailLoader()
            loader.queue.isSuspended = true
            defer { loader.queue.isSuspended = false }
            let pending = Task { await version.thumbnail(for: frame, pixels: 144, using: loader, arriving: nil) }
            let deadline = ContinuousClock.now + .seconds(10)
            while loader.queue.operationCount == 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(loader.queue.operationCount == 1)
            if cancel {
                pending.cancel()
            } else {
                try fixture.replace(2)
                try #require(model.forgetChangedSources())
                #expect(model.pictureSource(for: frame) != version)
            }
            loader.queue.isSuspended = false
            #expect(await pending.value == nil)

            // The fixture has a valid header but no embedded JPEG. Its current request
            // must still complete so the cell can show its missing-preview state.
            let next = model.pictureSource(for: frame)
            let result = try #require(await next.thumbnail(for: frame, pixels: 144, using: loader, arriving: nil))
            #expect(result.image == nil && !result.immediate)
        }
    }

    @Test func aReplacementMergeCanShowNewMembersOnTheFirstRefresh() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            let (merged, _) = try await Self.openMerged(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let added = merged.url.deletingLastPathComponent().appendingPathComponent("new.ARW")
            try FileManager.default.copyItem(at: fixture.raw(2), to: added)
            try writeMergeDocument([fixture.raw(0), added], base: 1)
            try #require(model.forgetChangedSources())
            let current = try #require(model.roll?.frames.first { $0.url == merged.url })
            let snapshot = try #require(FrameHeaders.shared.current(merged))
            #expect(current.baseURL == added)
            let source = model.pictureSource(for: current)
            #expect(source.isCurrent && source.matches(snapshot))
        }
    }

    @Test func theWatcherSeesAMemberChangeAndGo() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            let (merged, document) = try await Self.openMerged(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            #expect(merged.id == 0 && merged.name == "DSC01-merged")
            #expect(merged.rawURLs.map(\.lastPathComponent) == ["DSC01.ARW", "DSC02.ARW", "DSC03.ARW"])
            #expect(model.sourceStamp(for: merged) == SourceStamp.of(document))
            #expect(!model.forgetChangedSources())

            // A member written again at its size and capture time is noticed, and the frame's measurements go; it is taken
            // as the raw that was merged, on those, until a merge reads it whole (`MergeDocument.Member.isSame`).
            try fixture.replace(2)
            #expect(model.forgetChangedSources())
            #expect(model.sourceStamp(for: merged) == SourceStamp.of(document))
            #expect(!model.forgetChangedSources())

            // Written again at another size: the merged frame no longer has a header to trust, as a raw replaced unreadably.
            try writeSequenceHeader(fixture.raw(2), captured: AutoDecisionStateTests.captured(2), tail: Data("another size".utf8))
            #expect(model.forgetChangedSources())
            #expect(model.sourceStamp(for: merged) == nil)
            #expect(model.roll?.frames.first?.name == "DSC01-merged")
            #expect(!model.forgetChangedSources())

            // And a member gone.
            try writeMergeDocument((0..<3).map(fixture.raw), base: 1)
            #expect(model.forgetChangedSources())
            #expect(model.sourceStamp(for: merged) == SourceStamp.of(document))
            try FileManager.default.removeItem(at: fixture.raw(1))
            #expect(model.forgetChangedSources())
            #expect(model.sourceStamp(for: merged) == nil)

            // Opened again, the document is told as broken, and the members there are frames.
            await model.open(fixture.roll)
            if let restoration = model.manualRestoreTask { await restoration.value }
            let roll = try #require(model.roll)
            #expect(roll.frames.map(\.name).prefix(3) == ["DSC01", "DSC03", "DSC04"])
            #expect(roll.brokenMerges.map(\.member) == ["DSC02.ARW"] && roll.brokenMerges.map(\.problem) == [.missing])
        }
    }

    /// A merged frame's flag is kept by its document, as a raw's by the raw, and is there when the roll opens again.
    @Test func aMergedFramesFlagIsKeptByItsDocument() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            let (merged, document) = try await Self.openMerged(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            model.toggleFlag(merged)
            await model.flagSave?.value
            #expect(model.isFlagged(merged))
            let kept = try #require(model.flagStore.record(for: fixture.roll))
            #expect(kept.frames == [FlagRecord.Entry(merged, byteCount: RecipeStore.byteCount(of: document))])
            #expect(kept.frames.first?.fileName == "DSC01-merged.argentmerge")

            let again = fixture.model()
            try await AutoDecisionStateTests.open(fixture, in: again, through: gate)
            let reopened = try #require(again.roll?.frames.first)
            #expect(reopened.isMerged && again.isFlagged(reopened) && again.flaggedCount == 1)
            AutoDecisionStateTests.close(again, gate)
        }
    }

    @Test func showRAWInFinderShowsEveryMember() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            let (merged, _) = try await Self.openMerged(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let ordinary = try #require(model.roll?.frames[1])
            var revealed: [[URL]] = []
            let reveal = FinderReveal.show
            FinderReveal.show = { revealed.append($0) }
            defer { FinderReveal.show = reveal }
            FrameMenu.entries(for: [merged], on: .sheet, model: model).entry("frame.showRAW")?.choose()
            model.select(merged)
            model.select(ordinary, .toggle)
            model.showSelectionInFinder()
            let members = ["DSC01.ARW", "DSC02.ARW", "DSC03.ARW"]
            #expect(revealed.map { $0.map(\.lastPathComponent) } == [members, members + ["DSC04.ARW"]])
        }
    }

    /// The question counts the frames and the RAW files that leave with them; with no merged frame it is as it was.
    @Test func removeFromRollCountsTheRAWFilesThatLeave() {
        let folder = URL(fileURLWithPath: "/Rolls/Kyoto", isDirectory: true)
        let raw = { (name: String) in folder.appendingPathComponent(name) }
        let members = ["DSC04101.ARW", "DSC04102.ARW", "DSC04103.ARW"].map {
            Frame.Merge.Member(url: raw($0), info: ARWFrameInfo())
        }
        let document = MergeDocument(law: 1, registration: 1, base: 1, members: members.map {
            MergeDocument.Member(fileName: $0.url.lastPathComponent, byteCount: 1, captureDate: nil,
                                 sha256: String(repeating: "0", count: 64), exposureStops: 0)
        })
        let merged = Frame(id: 0, url: raw("DSC04101-merged.argentmerge"), info: ARWFrameInfo(),
                           merge: Frame.Merge(document: document, members: members))
        let ordinary = Frame(id: 1, url: raw("DSC04104.ARW"), info: ARWFrameInfo())

        let one = FrameRemoval([merged], roll: "Kyoto")
        #expect(one == FrameRemoval(count: 1, name: "DSC04101-merged", roll: "Kyoto", raws: 3))
        #expect(one.title == "Move DSC04101-merged to the Trash?")
        #expect(one.detail == "Its 3 RAW files leave \u{201C}Kyoto\u{201D} with its adjustments, and can be put back from the Trash in Finder. Developed files stay where they are.")
        let two = FrameRemoval([merged, ordinary], roll: "Kyoto")
        #expect(two.title == "Move 2 frames to the Trash?")
        #expect(two.detail == "Their 4 RAW files leave \u{201C}Kyoto\u{201D} with their adjustments, and can be put back from the Trash in Finder. Developed files stay where they are.")
        #expect(FrameRemoval([ordinary], roll: "Kyoto") == FrameRemoval(count: 1, name: "DSC04104", roll: "Kyoto"))
        #expect(FrameRemoval([ordinary], roll: "Kyoto").detail.hasPrefix("Its RAW file leaves \u{201C}Kyoto\u{201D} with its adjustments"))
        #expect(FrameRemoval([ordinary, ordinary], roll: "Kyoto").detail.hasPrefix("Their RAW files leave"))
    }

    // MARK: The import record

    /// A card of three raws imported, the first two then merged in the roll: the card's raws are all still in it.
    @Test func membersAreStillInTheRollAndTheRollCountsItsRawsAndShowsItsFrames() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let roll = try await fixture.importCard()
            let merged = try await fixture.merge(in: roll)
            #expect(model.roll?.frames.map(\.name) == [merged.name, "DSC00003"])
            let entry = try #require(model.library.first { $0.id == roll.id })
            #expect(entry.frameCount == 3 && entry.framesShown == 2)
            #expect(model.libraryFrameCount == 2)

            let review = try await fixture.scan()
            #expect(review.alreadyImported.count == 3)
            #expect(review.alreadyImported.values.allSatisfy { $0.rollID == roll.id && $0.state == .inRoll })
        }
    }

    /// Remove from Roll asks about the merged frame and its RAW files, trashes the document and every member, and marks
    /// each member removed by its name.
    @Test func removingAMergedFrameMarksEveryMemberRemoved() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let roll = try await fixture.importCard()
            let merged = try await fixture.merge(in: roll)
            var asked: [FrameRemoval] = []
            model.askAboutRemovingFrames = { asked.append($0); return true }
            model.removeFromRoll([merged])
            await model.frameMoveTask?.value
            #expect(asked == [FrameRemoval(count: 1, name: merged.name, roll: roll.name, raws: 2)])
            #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.trash.path).sorted()
                    == ["DSC00001-merged.argentmerge", "DSC00001.ARW", "DSC00002.ARW"])
            #expect(model.roll?.frames.map(\.name) == ["DSC00003"])
            let entry = try #require(model.library.first { $0.id == roll.id })
            #expect(entry.frameCount == 1 && entry.framesShown == 1)

            let review = try await fixture.scan()
            #expect(review.match("DSC00001") == AlreadyImportedMatch(rollID: roll.id, rollName: roll.name, state: .removed))
            #expect(review.match("DSC00002") == AlreadyImportedMatch(rollID: roll.id, rollName: roll.name, state: .removed))
            #expect(review.match("DSC00003")?.state == .inRoll)
        }
    }

    /// Move to Roll takes the document and every member, and their records follow them to the roll they went to.
    @Test func movingAMergedFrameTakesEveryMembersRecord() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let source = try await fixture.importCard()
            let merged = try await fixture.merge(in: source)
            let target = try fixture.emptyRoll("Kyoto")
            model.moveFrames([merged], toRoll: target.id)
            await model.frameMoveTask?.value
            let to = URL(fileURLWithPath: target.path, isDirectory: true)
            #expect(try FileManager.default.contentsOfDirectory(atPath: to.path).filter { !$0.hasPrefix(".") }.sorted()
                    == ["DSC00001-merged.argentmerge", "DSC00001.ARW", "DSC00002.ARW"])
            #expect(model.roll?.frames.map(\.name) == ["DSC00003"])
            #expect(model.library.first { $0.id == source.id }?.frameCount == 1)
            #expect(model.library.first { $0.id == target.id }?.frameCount == 2)
            #expect(model.importHistory.records(in: source.id).map(\.fingerprint.fileName) == ["dsc00003.arw"])
            #expect(Set(model.importHistory.records(in: target.id).map(\.fingerprint.fileName)) == ["dsc00001.arw", "dsc00002.arw"])
            let arrived = try await fixture.open(target)
            #expect(arrived.map(\.name) == ["DSC00001-merged"] && arrived[0].isMerged)

            let review = try await fixture.scan()
            #expect(review.match("DSC00001") == AlreadyImportedMatch(rollID: target.id, rollName: target.name, state: .inRoll))
            #expect(review.match("DSC00002") == AlreadyImportedMatch(rollID: target.id, rollName: target.name, state: .inRoll))
            #expect(review.match("DSC00003") == AlreadyImportedMatch(rollID: source.id, rollName: source.name, state: .inRoll))
        }
    }

    /// A missing member raw stops Move to Roll before anything moves, leaving the destination's import record and count untouched.
    @Test func movingAMergedFrameWithAMissingMemberLeavesTheDestinationClean() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let source = try await fixture.importCard()
            let merged = try await fixture.merge(in: source)
            let target = try fixture.emptyRoll("Kyoto")
            model.bookmarks.updateRoll(id: target.id) { $0.count(raws: 0, shown: 0) }
            model.library = model.bookmarks.rolls

            let missing = try #require(merged.rawURLs.last)
            try FileManager.default.removeItem(at: missing)

            model.moveFrames([merged], toRoll: target.id)
            await model.frameMoveTask?.value

            let to = URL(fileURLWithPath: target.path, isDirectory: true)
            #expect(try FileManager.default.contentsOfDirectory(atPath: to.path).isEmpty)
            #expect(model.importHistory.records(in: target.id).isEmpty)
            #expect(model.library.first { $0.id == target.id }?.frameCount == 0)
            #expect(FileManager.default.fileExists(atPath: merged.url.path))
            #expect(FileManager.default.fileExists(atPath: merged.rawURLs[0].path))
            #expect(model.roll?.frames.map(\.name) == [merged.name, "DSC00003"])

            model.unavailableRolls.insert(target.id)
            let review = try await fixture.scan()
            #expect(review.match("DSC00001")?.rollID == source.id)
            #expect(review.match("DSC00002")?.rollID != target.id)
        }
    }

    /// A partial move of a merged frame records only the moved member in the destination and keeps the stayed member out of its record and count.
    @Test func aPartialMoveOfAMergedFrameKeepsTheStayedMemberOutOfTheDestinationRecord() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let source = try await fixture.importCard()
            let merged = try await fixture.merge(in: source)
            let target = try fixture.emptyRoll("Kyoto")
            model.bookmarks.updateRoll(id: target.id) { $0.count(raws: 0, shown: 0) }
            model.library = model.bookmarks.rolls

            let movedMember = merged.rawURLs[0], stayedMember = merged.rawURLs[1]
            model.moveFrameFiles = { urls, folder in
                let document = urls[0]
                let destDoc = folder.appendingPathComponent(document.lastPathComponent)
                let destMoved = folder.appendingPathComponent(movedMember.lastPathComponent)
                try! FileManager.default.moveItem(at: document, to: destDoc)
                try! FileManager.default.moveItem(at: movedMember, to: destMoved)
                return [.partiallyMoved(destDoc, failures: [FrameFiles.CompanionFailure(file: stayedMember, message: "Locked")])]
            }

            model.moveFrames([merged], toRoll: target.id)
            await model.frameMoveTask?.value

            #expect(model.importHistory.records(in: target.id).map(\.fingerprint.fileName) == ["dsc00001.arw"])
            #expect(Set(model.importHistory.records(in: source.id).map(\.fingerprint.fileName)) == ["dsc00002.arw", "dsc00003.arw"])
            #expect(model.library.first { $0.id == target.id }?.frameCount == 1)
            #expect(model.library.first { $0.id == source.id }?.frameCount == 2)

            model.unavailableRolls.insert(target.id)
            let review = try await fixture.scan()
            #expect(review.match("DSC00001") == AlreadyImportedMatch(rollID: target.id, rollName: target.name, state: .notConnected))
            #expect(review.match("DSC00002") == AlreadyImportedMatch(rollID: source.id, rollName: source.name, state: .inRoll))
            #expect(review.match("DSC00003") == AlreadyImportedMatch(rollID: source.id, rollName: source.name, state: .inRoll))
        }
    }

    /// As `ImportRecordTests` sets a card and a library up: three raws on a card, a roll folder and a Trash of the test's own.
    private static func withCard(_ body: (Fixture) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("argent-merged-record-\(UUID().uuidString)")
        let volume = root.appendingPathComponent("Untitled")
        let dcim = volume.appendingPathComponent("DCIM/100MSDCF")
        let rolls = root.appendingPathComponent("Rolls"), trash = root.appendingPathComponent("Trash")
        defer { try? FileManager.default.removeItem(at: root) }
        for folder in [dcim, rolls, trash] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let raws = (1...3).map { dcim.appendingPathComponent(String(format: "DSC%05d.ARW", $0)) }
        for (index, raw) in raws.enumerated() {
            try writeSequenceHeader(raw, captured: "2026:11:11 10:00:0\(index)", tail: Data("\(index)".utf8))
        }
        let model = RollModel(bookmarks: BookmarkStore(file: root.appendingPathComponent("bookmarks.json"), securityScoped: false),
                              importHistory: ImportHistoryStore(file: root.appendingPathComponent("ImportHistory.json")),
                              stocksDirectory: rolls, decisions: AutoDecisionStore(library: rolls), flagStore: FlagStore(library: rolls),
                              recipeLibrary: rolls, previewCache: root.appendingPathComponent("Linear Previews"), digestsFile: nil,
                              presetStore: PresetStore(folder: root.appendingPathComponent("Presets", isDirectory: true)))
        let saved = UserDefaults.standard.data(forKey: ImportSettings.key)
        var settings = ImportSettings()
        settings.destination = .folder(rolls)
        settings.isCulling = false
        model.importSettings = settings
        UserDefaults.standard.set(saved, forKey: ImportSettings.key)
        model.keeperCopy = { try await KeeperCopy.run($0, to: $1, allowsRawsVolume: true, progress: $2) }
        model.askAboutRemovingFrames = { _ in true }
        model.trashFrames = { urls in
            FrameFiles.trash(urls) { url in
                let destination = trash.appendingPathComponent(url.lastPathComponent)
                try FileManager.default.moveItem(at: url, to: destination)
                return destination
            }
        }
        let card = Card(volume: volume, name: "Untitled", rawCount: raws.count)
        model.offer(card, announce: false)
        let failure: (any Error)?
        do {
            try await body(Fixture(model: model, card: card, root: root, trash: trash))
            failure = nil
        } catch {
            failure = error
        }
        model.closeImport()
        await model.finishWritesForQuit()
        if let failure { throw failure }
    }

    @MainActor private struct Fixture {
        let model: RollModel
        let card: Card
        let root: URL
        let trash: URL

        func scan() async throws -> ImportReview {
            model.startImport(card)
            await model.importTask?.value
            guard case .reviewing(let review) = model.importSession else { throw CocoaError(.featureUnsupported) }
            model.closeImport()
            return review
        }

        func importCard() async throws -> BookmarkStore.LibraryRoll {
            model.startImport(card)
            await model.importTask?.value
            model.startCopy()
            await model.importTask?.value
            return try #require(model.library.first)
        }

        func open(_ roll: BookmarkStore.LibraryRoll) async throws -> [Frame] {
            await model.open(URL(fileURLWithPath: roll.path, isDirectory: true))
            await model.manualRestoreTask?.value
            return try #require(model.roll?.frames)
        }

        /// The roll's first two raws merged, the second the base, and the roll opened again: its merged frame.
        func merge(in roll: BookmarkStore.LibraryRoll) async throws -> Frame {
            let folder = URL(fileURLWithPath: roll.path, isDirectory: true)
            try writeMergeDocument(["DSC00001.ARW", "DSC00002.ARW"].map(folder.appendingPathComponent), base: 1)
            let frames = try await open(roll)
            return try #require(frames.first { $0.isMerged })
        }

        func emptyRoll(_ name: String) throws -> BookmarkStore.LibraryRoll {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let roll = try #require(model.bookmarks.addRoll(folder, origin: .inPlace))
            model.library = model.bookmarks.rolls
            return roll
        }
    }
}

private extension ImportReview {
    /// The record's match for the card's frame `name`.
    func match(_ name: String) -> AlreadyImportedMatch? {
        frames.first { $0.name == name }.flatMap { alreadyImported[$0.id] }
    }
}

import AppKit
import ArgentCore
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import Synchronization
import Testing
@testable import ArgentApp
@testable import ArgentRoll

@MainActor @Suite(.serialized) struct ImportSessionTests {
    @Test func aScanMovesFromIdleThroughScanningToReviewing() async throws {
        try await Self.withCard(frames: 4) { model, card in
            #expect(model.importSession == .idle)
            #expect(model.cards == [card])
            model.startImport(card)
            #expect(model.importSession == .scanning(card: card, done: 0, of: 4))
            #expect(model.workspacePage == .importReview)
            #expect(model.cards.isEmpty)

            await model.importTask?.value
            guard case .reviewing(let review) = model.importSession else {
                Issue.record("not reviewing: \(model.importSession)")
                return
            }
            #expect(review.frames.map(\.name) == ["DSC00001", "DSC00002", "DSC00003", "DSC00004"])
            #expect(review.frames.allSatisfy { $0.frame?.url.lastPathComponent == $0.name + ".ARW" })
            #expect(review.count(.all) == 4)
        }
    }

    @Test func anOverrideFlipsOneVerdictAndTheCounts() {
        var review = Self.review()
        #expect(review.summary == "3 to import, 3 left on the card")
        #expect(review.badge("DSC1.ARW") == .reason(.failed))

        review.toggle("DSC1.ARW")
        #expect(review.isKept("DSC1.ARW"))
        #expect(review.isChanged("DSC1.ARW"))
        #expect(review.badge("DSC1.ARW") == .changedToImport)
        #expect(review.summary == "4 to import, 2 left on the card")

        review.toggle("DSC1.ARW")
        #expect(!review.isChanged("DSC1.ARW"))
        #expect(review.summary == "3 to import, 3 left on the card")
    }

    /// Several frames selected in the review: a Command-click and a Shift-click select without changing where a frame
    /// goes; a click on one of several, and Space, send them all the way that frame goes; an arrow leaves one selected.
    @Test func severalFramesAreSelectedAndSentTogether() {
        var review = Self.review()
        let ids = review.frames.map(\.id)
        review.click(ids[1], .toggle)
        #expect(review.selection == ids[1] && review.selected == [ids[1]] && review.isKept(ids[1]), "nothing selected yet: it alone, not toggled")
        review.click(ids[4], .range)
        #expect(review.selection == ids[4] && review.selectedFrames == Array(ids[1...4]))
        review.click(ids[0], .toggle)
        #expect(review.selectedFrames == Array(ids[0...4]) && review.selection == ids[0])
        review.click(ids[2], .toggle)
        #expect(review.selectedFrames == [ids[0], ids[1], ids[3], ids[4]])
        #expect(review.summary == "3 to import, 3 left on the card", "selecting sends no frame anywhere")

        // A click on one of them: DSC2 was to import, so all four are left; again, and all four are to import.
        review.click(ids[1], .alone)
        #expect([ids[0], ids[1], ids[3], ids[4]].allSatisfy { !review.isKept($0) } && review.selected.count == 4)
        #expect(review.summary == "1 to import, 5 left on the card")
        review.click(ids[1], .alone)
        #expect(review.summary == "5 to import, 1 left on the card" && review.selection == ids[1])
        // Space: the way the lead goes.
        review.toggleSelected()
        #expect(review.summary == "1 to import, 5 left on the card")
        // A click on a frame that is not one of them: it alone, sent the other way.
        review.click(ids[5], .alone)
        #expect(review.selected == [ids[5]] && !review.isKept(ids[5]))
        review.toggleSelected()
        #expect(review.isKept(ids[5]))

        // Shift with an arrow extends from where it started; an arrow alone leaves one frame.
        review.selection = ids[2]
        review.moveSelection(by: 2, extending: true)
        #expect(review.selectedFrames == Array(ids[2...4]) && review.selection == ids[4])
        review.moveSelection(by: -3, extending: true)
        #expect(review.selectedFrames == Array(ids[1...2]))
        review.selectEnd(last: true, extending: true)
        #expect(review.selectedFrames == Array(ids[2...5]))
        review.moveSelection(by: -1)
        #expect(review.selected == [ids[4]])
        review.selectAll()
        #expect(review.selected.count == 6 && review.selection == ids[4])
        #expect(review.framesActedOn(from: ids[0]).count == 6 && review.framesActedOn(from: ids[4]).count == 6)
        review.selection = ids[0]
        #expect(review.framesActedOn(from: ids[3]) == [ids[3]])
    }

    /// The frames selected that a filter leaves out leave the selection, and the review's menu sends the frames it is
    /// opened on, selecting a frame that is not one of several first.
    @Test func theFilterKeepsShownFramesSelectedAndTheMenuSendsThem() async throws {
        try await Self.withCard(frames: 4) { model, card in
            model.startImport(card)
            await model.importTask?.value
            guard case .reviewing(let first) = model.importSession else {
                Issue.record("not reviewing: \(model.importSession)")
                return
            }
            let ids = first.frames.map(\.id)
            @MainActor func review() -> ImportReview {
                if case .reviewing(let review) = model.importSession { return review }
                return first
            }
            // Every frame to import but the second, whatever the cull made of them.
            model.reviewImport { $0.setKept(true, for: ids) }
            model.reviewImport { $0.setKept(false, for: [ids[1]]) }
            model.reviewImport { $0.selection = ids[0] }
            model.reviewImport { $0.selectAll() }
            model.reviewImport { $0.show(.toImport) }
            #expect(review().selectedFrames == [ids[0], ids[2], ids[3]] && review().selection == ids[0])

            // The menu on one of the three: theirs.
            let several = ImportMenu.entries(on: ids[2], model: model)
            #expect(several.titles == ["Import 3 Frames", "Leave 3 Frames on the Card", "—", "Select All"])
            #expect(several.entry("import.take")?.isEnabled == false && several.entry("import.leave")?.isEnabled == true)
            several.entry("import.leave")?.choose()
            #expect(review().importCount == 0 && review().selected.count == 3)
            #expect(ImportMenu.entries(on: ids[2], model: model).entry("import.take")?.isEnabled == true)

            // On a frame that is not one of several: it is selected, and nothing of where it goes changes.
            model.reviewImport { $0.show(.all) }
            model.reviewImport { $0.selection = ids[0] }
            let one = ImportMenu.entries(on: ids[3], model: model)
            #expect(one.titles == ["Import", "Leave on the Card", "—", "Select All"])
            #expect(review().selection == ids[3] && review().selected == [ids[3]] && review().importCount == 0)
            one.entry("import.take")?.choose()
            #expect(review().isKept(ids[3]) && review().importCount == 1)
            // The ground: Select All alone.
            let ground = ImportMenu.entries(on: nil, model: model)
            #expect(ground.titles == ["Select All"])
            ground.entry("import.selectAll")?.choose()
            #expect(review().selected.count == 4)
        }
    }

    @Test func aFrameChangedUnderAFilterKeepsItsPlaceUntilTheFilterIsChosenAgain() {
        var review = Self.review()
        review.show(.left)
        #expect(review.shown.map(\.id) == ["DSC1.ARW", "DSC3.ARW", "DSC5.ARW"])

        review.toggle("DSC3.ARW")
        #expect(review.shown.map(\.id) == ["DSC1.ARW", "DSC3.ARW", "DSC5.ARW"])
        #expect(review.count(.left) == 2)

        review.show(.left)
        #expect(review.shown.map(\.id) == ["DSC1.ARW", "DSC5.ARW"])
        #expect(review.selection == nil)
    }

    @Test func leavingAKeeperOnTheCardLeavesItsSameMomentFramesAsTheyWere() {
        var review = Self.review()
        #expect(review.badge("DSC5.ARW") == .reason(.sameMoment(keeper: "DSC4.ARW")))

        review.toggle("DSC4.ARW")
        #expect(!review.isKept("DSC4.ARW"))
        #expect(!review.isKept("DSC5.ARW"))
        #expect(review.badge("DSC5.ARW")?.text == "Same moment as DSC4")
    }

    @Test func aChangeInSettingsJudgesTheFramesAgainAndKeepsThePhotographersChanges() {
        var review = Self.review()
        review.toggle("DSC1.ARW")
        review.toggle("DSC3.ARW")
        #expect(review.badge("DSC3.ARW") == .changedToImport)

        var loose = CullSettings()
        SoftFocusChoice.loose.apply(to: &loose)
        review.judge(with: loose)
        #expect(review.badge("DSC1.ARW") == .changedToImport)
        #expect(review.isKept("DSC3.ARW"))
        #expect(!review.isChanged("DSC3.ARW"))
        #expect(review.badge("DSC3.ARW") == nil)
        #expect(review.summary == "5 to import, 1 left on the card")

        review.judge(with: CullSettings())
        #expect(review.isKept("DSC3.ARW"))
        #expect(review.badge("DSC3.ARW") == .changedToImport)
        #expect(review.summary == "5 to import, 1 left on the card")
    }

    @Test func aFrameSentBackAndForthKeepsItsLastPlaceThroughAChangeInSettings() {
        var review = Self.review()
        var loose = CullSettings()
        SoftFocusChoice.loose.apply(to: &loose)
        review.judge(with: loose)
        review.toggle("DSC3.ARW")
        review.toggle("DSC3.ARW")
        #expect(review.isKept("DSC3.ARW"))
        #expect(!review.isChanged("DSC3.ARW"))

        review.judge(with: CullSettings())
        #expect(review.isKept("DSC3.ARW"))
        #expect(review.badge("DSC3.ARW") == .changedToImport)
    }

    @Test func aSettingChangedWhileTheCardIsReadJudgesTheReview() async throws {
        try await Self.withCard(frames: 2) { model, card in
            let saved = model.importSettings
            defer { model.importSettings = saved }
            model.importSettings.isCulling = true
            model.importSettings.cull.failedBelow = -2
            model.startImport(card)
            model.importSettings.cull.failedBelow = 2
            await model.importTask?.value
            guard case .reviewing(let review) = model.importSession else {
                Issue.record("not reviewing: \(model.importSession)")
                return
            }
            #expect(review.summary == "0 to import, 2 left on the card")
            #expect(review.frames.map { review.badge($0.id)?.text } == ["Failed frame", "Failed frame"])
        }
    }

    @Test func readingCountsTheFramesUp() async throws {
        let frames = 2 * CardCull.lanes + 2
        try await Self.withCard(frames: frames) { model, card in
            model.startImport(card)
            #expect(ImportTopBar.subtitle(model.importSession) == "Reading \(frames) frames")
            var counts: [Int] = []
            while case .scanning(_, let done, let total) = model.importSession, total == frames {
                if counts.last != done { counts.append(done) }
                try await Task.sleep(for: .milliseconds(1))
            }
            #expect(counts.first == 0)
            #expect(counts == counts.sorted())
            #expect(counts.count >= 2)
        }
    }

    @Test func eachReasonReadsOnItsBadgeAndToVoiceOver() {
        var review = Self.review()
        #expect(review.badge("DSC1.ARW")?.text == "Failed frame")
        #expect(review.badge("DSC3.ARW")?.text == "Soft focus")
        #expect(review.badge("DSC5.ARW")?.text == "Same moment as DSC4")
        #expect(Self.cellText("DSC5.ARW", in: review) == "DSC5, left on the card, Same moment as DSC4")
        #expect(Self.cellText("DSC2.ARW", in: review) == "DSC2, to import")

        review.judge(with: CullSettings(softFocusBelow: 0.2, eyesClosedBelow: 0.3))
        #expect(review.badge("DSC3.ARW")?.text == "Eyes closed")
        #expect(Self.cellText("DSC3.ARW", in: review) == "DSC3, left on the card, Eyes closed")

        review.toggle("DSC1.ARW")
        #expect(review.badge("DSC1.ARW")?.text == "To import")
        #expect(Self.cellText("DSC1.ARW", in: review) == "DSC1, to import, changed")
        review.toggle("DSC2.ARW")
        #expect(review.badge("DSC2.ARW")?.text == "Left on the card")
        #expect(Self.cellText("DSC2.ARW", in: review) == "DSC2, left on the card, changed")

        let keeper = ImportBadge.reason(.sameMoment(keeper: "DCIM/100MSDCF/DSC04433.ARW"))
        #expect(keeper.text == "Same moment as DSC04433")
    }

    @Test(arguments: [false, true]) func frameWordingMatchesTheImportSource(isFolder: Bool) throws {
        var review = Self.review(isFolder: isFolder)
        let place = isFolder ? "in the folder" : "on the card"
        let kept = try #require(Self.cellInputs("DSC2.ARW", in: review))
        #expect(kept.badge == nil)
        #expect(ImportCell.helpText(kept) == "To import. Click to leave it \(place).")
        #expect(ImportCell.accessibilityText(kept) == "DSC2, to import")

        review.toggle("DSC2.ARW")
        let left = try #require(Self.cellInputs("DSC2.ARW", in: review))
        #expect(left.badge?.text == "Left \(place)")
        #expect(ImportCell.helpText(left) == "Left \(place). Click to import it.")
        #expect(ImportCell.accessibilityText(left) == "DSC2, left \(place), changed")

        let culled = try #require(Self.cellInputs("DSC5.ARW", in: review))
        #expect(culled.badge?.text == "Same moment as DSC4")
        #expect(ImportCell.helpText(culled) == "Same moment as DSC4. Click to import it.")
        #expect(ImportCell.accessibilityText(culled) == "DSC5, left \(place), Same moment as DSC4")
    }

    @Test func theTopBarAndTheFilterSayWhatTheSpecSays() {
        let review = Self.review()
        #expect(ImportTopBar.subtitle(.scanning(card: review.card, done: 0, of: 24)) == "Reading 24 frames")
        #expect(ImportTopBar.subtitle(.scanning(card: review.card, done: 0, of: 1)) == "Reading 1 frame")
        #expect(ImportTopBar.subtitle(.reviewing(review)) == "3 to import, 3 left on the card")
        #expect(ImportTopBar.importTitle(.reviewing(review)) == "Import 3 frames")
        #expect(ImportFilter.allCases.map(\.title) == ["All", "To import", "Left on the card", "Already in a roll"])
        #expect(review.filters == [.all, .toImport, .left])
    }

    @Test func openingARollDuringAReviewEndsTheImportAndShowsTheRoll() async throws {
        try await Self.withCard(frames: 2) { model, card in
            model.startImport(card)
            await model.importTask?.value
            await model.open(card.volume)
            #expect(model.importSession == .idle)
            #expect(model.workspacePage == .roll)
            #expect(model.roll?.frames.count == 2)
            #expect(model.cards.isEmpty)
        }
    }

    @Test func anOpenThatFailsDuringAReviewSaysWhyOnTheRollsPage() async throws {
        try await Self.withCard(frames: 2) { model, card in
            let empty = card.volume.deletingLastPathComponent().appendingPathComponent("Empty")
            try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
            model.startImport(card)
            await model.importTask?.value
            await model.open(empty)
            #expect(model.importSession == .idle)
            #expect(model.workspacePage == .rolls)
            #expect(model.message == "No ARW files in Empty")
            #expect(model.cards == [card])
        }
    }

    @Test func aHeaderScanThatIsCancelledReadsNoMoreHeaders() async throws {
        try await Self.withCard(frames: 4) { _, card in
            let scan = Task { () -> Roll in
                withUnsafeCurrentTask { $0?.cancel() }
                return await RollScanner.scan(card.volume)
            }
            #expect(await scan.value.frames.isEmpty)
        }
    }

    @Test func closingAScanReturnsToIdleAndOffersTheCardAgain() async throws {
        try await Self.withCard(frames: 2 * CardCull.lanes + 2) { model, card in
            model.startImport(card)
            model.closeImport()
            #expect(model.importSession == .idle)
            #expect(model.workspacePage == .rolls)
            #expect(model.cards == [card])

            await model.importTask?.value
            #expect(model.importSession == .idle)
        }
    }

    @Test func aScanClosedAndBegunAgainEndsAsTheSecondOne() async throws {
        try await Self.withCard(frames: 2 * CardCull.lanes + 2) { model, card in
            model.startImport(card)
            let first = model.importTask
            model.closeImport()
            model.startImport(card)
            await first?.value
            #expect(model.importSession.card == card)
            #expect(model.importSession != .idle)

            await model.importTask?.value
            guard case .reviewing(let review) = model.importSession else {
                Issue.record("not reviewing: \(model.importSession)")
                return
            }
            #expect(review.count(.all) == 2 * CardCull.lanes + 2)
        }
    }

    @Test func aCardEjectedDuringAScanEndsInFailedWithTheCardsName() async throws {
        try await Self.withCard(frames: 2 * CardCull.lanes + 2) { model, card in
            model.startImport(card)
            model.importCardRemoved(card.volume)
            #expect(model.importSession == .failed(card: card, message: "Card Untitled was removed"))
            #expect(model.workspacePage == .importReview)

            model.closeImport()
            try FileManager.default.removeItem(at: card.volume)
            model.startImport(card)
            await model.importTask?.value
            #expect(model.importSession == .failed(card: card, message: "Card Untitled was removed"))
            model.closeImport()
            #expect(model.cards.isEmpty)
        }
    }

    @Test func aCardThatCannotBeReadEndsInFailedWithTheConsentHint() async throws {
        try await Self.withCard(frames: 2) { model, card in
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: card.volume.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: card.volume.path) }
            model.startImport(card)
            await model.importTask?.value
            #expect(model.importSession == .failed(card: card, message: RollModel.mayNotReadText("Untitled")))
        }
    }

    @Test func aCardThatIsNotAFolderEndsInFailedWithItsName() async throws {
        try await Self.withCard(frames: 1) { model, card in
            try FileManager.default.removeItem(at: card.volume)
            try Data().write(to: card.volume)
            model.startImport(card)
            await model.importTask?.value
            #expect(model.importSession == .failed(card: card, message: "Argent could not read Untitled"))
        }
    }

    @Test func aCardWhoseFoldersCannotBeListedIsNotImportedAndSaysWhy() async throws {
        try await Self.withCard(frames: 1) { model, card in
            let unlisted = Card(volume: card.volume, name: "Untitled", rawCount: nil)
            #expect(!model.canImport(unlisted))
            #expect(model.importHelp(unlisted) == RollModel.mayNotReadText("Untitled"))
            model.startImport(unlisted)
            #expect(model.importSession == .idle)
        }
    }

    @Test func aCopyMovesFromReviewingThroughCopyingAndFinishedToTheRoll() async throws {
        try await Self.withCopy(frames: 4) { model, card, folder in
            let review = try await Self.reviewKeepingEveryFrame(card, on: model)
            model.startCopy()
            let states = await Self.follow(model)
            #expect(states.first == .copying(review, folder: folder, done: 0, of: 4))
            #expect(states.dropLast(2).last == .copying(review, folder: folder, done: 4, of: 4))
            #expect(states.suffix(2) == [.finished(card: card, folder: folder, new: 4, of: 4), .idle])
            let counts = states.compactMap { state -> Int? in if case .copying(_, _, let done, _) = state { done } else { nil } }
            #expect(counts == counts.sorted())

            // The copy went on behind the Rolls page; the roll joins the library as imported, and is not opened over it.
            #expect(model.workspacePage == .rolls)
            #expect(model.roll == nil)
            let entry = try #require(model.library.first)
            #expect(model.library.count == 1 && entry.path == folder.canonicalPath && entry.name == "2026-11-11")
            #expect(entry.origin == .imported && entry.source == "Untitled" && entry.frameCount == 4)
            let notice = try #require(model.importNotice)
            #expect(notice.roll == entry.id && notice.folder.canonicalPath == folder.canonicalPath)
            #expect(notice.copied == 4 && notice.left == 0 && !notice.isFolder && notice.ejectable == nil)
            #expect(notice.text == "4 frames imported into 2026-11-11")

            // Open roll on the notice opens it.
            model.importNotice = nil
            model.openLibraryRoll(id: entry.id)
            for _ in 0..<500 where model.roll == nil || model.isScanning { try await Task.sleep(for: .milliseconds(10)) }
            #expect(model.workspacePage == .roll)
            #expect(model.roll?.folder.canonicalPath == folder.canonicalPath)
            #expect(model.roll?.frames.map(\.url.lastPathComponent) == ["DSC00001.ARW", "DSC00002.ARW", "DSC00003.ARW", "DSC00004.ARW"])
            for number in 1...4 {
                let name = String(format: "DCIM/100MSDCF/DSC%05d.ARW", number)
                #expect(try Data(contentsOf: folder.appendingPathComponent((name as NSString).lastPathComponent))
                        == Data(contentsOf: card.volume.appendingPathComponent(name)))
            }
        }
    }

    @Test func aSecondImportOfTheCardFindsEveryFrameThereAndKeepsOneRoll() async throws {
        try await Self.withCopy(frames: 3) { model, card, folder in
            model.importSettings.isCulling = false
            try await Self.reviewKeepingEveryFrame(card, on: model)
            model.startCopy()
            await model.importTask?.value

            model.startImport(card)
            await model.importTask?.value
            let review = try #require(model.importSession.review)
            #expect(review.frames.count == 3 && review.importCount == 0)
            #expect(review.count(.alreadyInRoll) == 3)
            model.startCopy()
            await model.importTask?.value
            #expect(model.importSession == .reviewing(review))
            #expect(model.library.count == 1 && model.library.first?.frameCount == 3)
            #expect(model.library.first?.path == folder.canonicalPath)
            #expect(model.importNotice == nil)
        }
    }

    @Test(arguments: [false, true])
    func aConflictComesBackToTheReviewNamingTheFrameAndKeepsTheOthersCopied(sameSize: Bool) async throws {
        try await Self.withCopy(frames: 4) { model, card, folder in
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let other = folder.appendingPathComponent("DSC00002.ARW")
            var conflict = Data("another frame".utf8)
            if sameSize {
                let raw = card.volume.appendingPathComponent("DCIM/100MSDCF/DSC00002.ARW")
                conflict = try Data(contentsOf: raw)
                conflict[conflict.startIndex] ^= 1
                let verified = card.volume.appendingPathComponent("DCIM/100MSDCF/DSC00001.ARW")
                try FileManager.default.copyItem(at: verified, to: folder.appendingPathComponent(verified.lastPathComponent))
            }
            try conflict.write(to: other)
            let chosen = try await Self.reviewKeepingEveryFrame(card, on: model)
            model.startCopy()
            await model.importTask?.value

            let review = try #require(model.importSession.review, "not reviewing: \(model.importSession)")
            #expect(review.keepers == chosen.keepers)
            let message = "\(DevelopStatusText.abbreviated(folder)) already holds a different DSC00002.ARW: move it away, then import again"
            #expect(review.stop?.failure == message)
            #expect(review.stop?.text == message + ". 3 frames are in 2026-11-11 already, and Import copies only the rest")
            #expect(review.stop?.imported == ImportedFrames(count: 3, folder: folder))
            #expect(model.workspacePage == .importReview)
            #expect(try Data(contentsOf: other) == conflict)
            #expect(model.roll == nil)

            try FileManager.default.removeItem(at: other)
            model.startCopy()
            let states = await Self.follow(model)
            #expect(states.suffix(2) == [.finished(card: card, folder: folder, new: 1, of: 4), .idle])
        }
    }

    @Test func aSameSizeConflictAloneDoesNotClaimAnyFramesAlreadyImported() async throws {
        try await Self.withCopy(frames: 1) { model, card, folder in
            let raw = card.volume.appendingPathComponent("DCIM/100MSDCF/DSC00001.ARW")
            var conflict = try Data(contentsOf: raw)
            conflict[conflict.startIndex] ^= 1
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let other = folder.appendingPathComponent(raw.lastPathComponent)
            try conflict.write(to: other)
            try await Self.reviewKeepingEveryFrame(card, on: model)
            model.startCopy()
            await model.importTask?.value

            let stop = try #require(model.importSession.review?.stop)
            #expect(stop.text == "\(DevelopStatusText.abbreviated(folder)) already holds a different DSC00001.ARW: move it away, then import again")
            #expect(stop.imported == nil)
            #expect(try Data(contentsOf: other) == conflict)
        }
    }

    @Test func aCancelledCopyComesBackToTheReviewAsItWasAndImportCopiesTheRest() async throws {
        try await Self.withCopy(frames: 10) { model, card, folder in
            model.importSettings.cull.failedBelow = 2
            let copy = model.keeperCopy
            model.keeperCopy = Self.holding(at: "DSC00002.ARW", copy)
            let chosen = try await Self.reviewKeepingEveryFrame(card, on: model)
            #expect(chosen.importCount == 10)
            #expect(chosen.frames.allSatisfy { chosen.isChanged($0.id) })
            model.startCopy()
            let task = model.importTask
            await Self.copied(atLeast: 1, by: model)
            model.cancelCopy()
            await task?.value

            let review = try #require(model.importSession.review, "not reviewing: \(model.importSession)")
            #expect(review.importCount == 10)
            #expect(review.frames.allSatisfy { review.isChanged($0.id) })
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            #expect(!names.contains { $0.contains(".partial-") })
            #expect((1..<10).contains(names.count))
            #expect(review.stop?.imported == ImportedFrames(count: names.count, folder: folder))
            #expect(review.stop?.text == "\(RollModel.framesText(names.count)) \(names.count == 1 ? "is" : "are") in 2026-11-11 already, "
                    + "and Import copies only the rest")
            #expect(model.cards.isEmpty)

            model.keeperCopy = copy
            model.startCopy()
            let states = await Self.follow(model)
            #expect(states.suffix(2) == [.finished(card: card, folder: folder, new: 10 - names.count, of: 10), .idle])
            #expect(model.library.first?.frameCount == 10)
        }
    }

    @Test func aCardEjectedWhileCopyingEndsInFailedAndSaysWhatIsInTheFolder() async throws {
        try await Self.withCopy(frames: 10) { model, card, folder in
            model.keeperCopy = Self.holding(at: "DSC00002.ARW", model.keeperCopy)
            try await Self.reviewKeepingEveryFrame(card, on: model)
            model.startCopy()
            let task = model.importTask
            await Self.copied(atLeast: 1, by: model)
            try FileManager.default.removeItem(at: card.volume)
            model.importCardRemoved(card.volume)
            await task?.value
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            #expect(!names.contains { $0.contains(".partial-") })
            #expect(model.importSession == .failed(card: card, message: "Card Untitled was removed",
                                                   imported: ImportedFrames(count: names.count, folder: folder)))
        }
    }

    @Test func aFrameThatLandsAsTheCardIsEjectedIsCounted() async throws {
        try await Self.withCopy(frames: 1) { model, card, folder in
            let copy = model.keeperCopy
            model.keeperCopy = { raws, destination, progress in
                try await copy(raws, destination) { raw, outcome in
                    await MainActor.run {
                        try? FileManager.default.removeItem(at: card.volume)
                        model.importCardRemoved(card.volume)
                    }
                    await progress(raw, outcome)
                }
            }
            try await Self.reviewKeepingEveryFrame(card, on: model)
            model.startCopy()
            await model.importTask?.value
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["DSC00001.ARW"])
            #expect(model.importSession == .failed(card: card, message: "Card Untitled was removed",
                                                   imported: ImportedFrames(count: 1, folder: folder)))
        }
    }

    @Test func aCardPulledMidCopyIsRemovedAtOnceThoughItsMountPointStays() async throws {
        try await Self.withCopy(frames: 2) { model, card, folder in
            model.keeperCopy = { raws, _, _ in
                try FileManager.default.moveItem(at: card.volume, to: card.volume.deletingLastPathComponent().appendingPathComponent("Pulled"))
                try FileManager.default.createDirectory(at: card.volume, withIntermediateDirectories: false)
                throw KeeperCopy.Stopped(raw: raws[0], outcome: .failed(.unreadable("Device not configured")))
            }
            try await Self.reviewKeepingEveryFrame(card, on: model)
            model.startCopy()
            await model.importTask?.value
            #expect(model.importSession == .failed(card: card, message: "Card Untitled was removed"))
        }
    }

    enum CopyStop: CaseIterable {
        case unreadable, changedWhileRead, readBackMismatch, unwritable, unreadableBeforeAnyCopy, unwritableBeforeAnyCopy, folderOnCard
    }

    @Test(arguments: CopyStop.allCases)
    func aCopyThatStopsSaysWhyInTheSpecsWords(_ stop: CopyStop) async throws {
        try await Self.withCopy(frames: 2) { model, card, folder in
            let raw = card.volume.appendingPathComponent("DCIM/100MSDCF/DSC00002.ARW"), place = DevelopStatusText.abbreviated(folder)
            let (error, expected): (any Error, String) = switch stop {
            case .unreadable:
                (KeeperCopy.Stopped(raw: raw, outcome: .failed(.unreadable("Input/output error"))), "Argent could not read DSC00002 on Untitled")
            case .changedWhileRead:
                (KeeperCopy.Stopped(raw: raw, outcome: .failed(.changedWhileRead)), "DSC00002 changed on Untitled while Argent copied it: import again")
            case .readBackMismatch:
                (KeeperCopy.Stopped(raw: raw, outcome: .failed(.readBackMismatch)),
                 "The copy of DSC00002 in \(place) does not match the frame on Untitled: import again")
            case .unwritable:
                (KeeperCopy.Stopped(raw: raw, outcome: .failed(.unwritable("No space left on device"))),
                 "Argent could not write to \(place): No space left on device")
            case .unreadableBeforeAnyCopy:
                (KeeperCopy.Failure.unreadable("DSC00002.ARW: Operation not permitted"), "Argent could not read Untitled")
            case .unwritableBeforeAnyCopy:
                (KeeperCopy.Failure.unwritable("The volume is read only."), "Argent could not write to \(place): The volume is read only.")
            case .folderOnCard:
                (KeeperCopy.Failure.folderOnCard(folder.path), "Argent never writes to the card: choose another folder in Copy to")
            }
            model.keeperCopy = { _, _, _ in throw error }
            try await Self.reviewKeepingEveryFrame(card, on: model)
            model.startCopy()
            await model.importTask?.value
            #expect(model.importSession.review?.stop?.failure == expected)
        }
    }

    @Test func aFinishedImportLeavesItsCardToFileImportCardButOffersItNotOverTheRoll() async throws {
        try await Self.withCopy(frames: 2) { model, card, folder in
            try await Self.reviewKeepingEveryFrame(card, on: model)
            model.startCopy()
            _ = await Self.follow(model)
            #expect(model.library.first?.path == folder.canonicalPath)
            #expect(model.offeredCard == nil)
            #expect(model.menuState.card == "Untitled")
            #expect(model.menuState.canImportCard)
        }
    }

    /// An import leaves the roll open now as it was: its copy goes on behind the Rolls page, and the roll is one click back.
    @Test func anImportLeavesTheRollOpenNowAsItWas() async throws {
        try await Self.withCopy(frames: 2) { model, card, folder in
            let other = card.volume.deletingLastPathComponent().appendingPathComponent("Other")
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: card.volume.appendingPathComponent("DCIM/100MSDCF/DSC00001.ARW"),
                                             to: other.appendingPathComponent("DSC00001.ARW"))
            await model.open(other)
            if let restore = model.manualRestoreTask { await restore.value }

            try await Self.reviewKeepingEveryFrame(card, on: model)
            #expect(model.workspacePage == .importReview)
            model.startCopy()
            #expect(model.workspacePage == .rolls)
            // The roll open now can be shown while the copy goes on; Close on a copy does nothing.
            model.showRoll()
            #expect(model.workspacePage == .roll)
            model.closeImport()
            #expect(model.importSession.isCopying)
            _ = await Self.follow(model)
            #expect(model.importSession == .idle)
            #expect(model.roll?.folder.canonicalPath == other.canonicalPath)
            #expect(model.importNotice?.folder.canonicalPath == folder.canonicalPath)
            #expect(Set(model.library.map(\.name)) == ["Other", "2026-11-11"])
        }
    }

    /// A folder without raws gives no import, as it gives no roll.
    @Test func aFolderWithoutRawsGivesNoReview() async throws {
        try await Self.withCard(frames: 1) { model, card in
            let empty = card.volume.deletingLastPathComponent().appendingPathComponent("Empty")
            try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
            model.startImport(folder: empty)
            await model.importTask?.value
            #expect(model.importSession == .idle)
            #expect(model.workspacePage == .rolls)
            #expect(model.message == "No ARW files in Empty")
            #expect(!model.importsFolder)
        }
    }

    /// An import into the roll open now leaves it as it was: the frame open and its selection stay, and the roll is not read again.
    @Test func anImportIntoTheRollOpenNowLeavesItAsItWas() async throws {
        try await Self.withCopy(frames: 2) { model, card, folder in
            try await Self.reviewKeepingEveryFrame(card, on: model)
            model.startCopy()
            _ = await Self.follow(model)
            model.openLibraryRoll(id: try #require(model.library.first?.id))
            for _ in 0..<500 where model.roll == nil || model.isScanning { try await Task.sleep(for: .milliseconds(10)) }
            #expect(model.roll != nil && !model.isScanning)
            model.openFrame()
            let selection = model.selection

            try await Self.reviewKeepingEveryFrame(card, on: model)
            model.startCopy()
            _ = await Self.follow(model)
            #expect(model.isFrameOpen)
            #expect(model.selection == selection)
            #expect(model.roll?.folder.canonicalPath == folder.canonicalPath)
        }
    }

    /// A roll is dated by the first of the frames imported, not the first on the card.
    @Test func anImportedRollIsDatedByTheFramesImported() async throws {
        try await Self.withCopy(frames: 3) { model, card, _ in
            let review = try await Self.reviewKeepingEveryFrame(card, on: model)
            let first = try #require(review.firstCaptureDate)
            model.reviewImport { $0.toggle(review.frames[0].id) }
            model.startCopy()
            _ = await Self.follow(model)
            #expect(try #require(model.library.first?.firstCapture) > first)
        }
    }

    /// Cull off: every frame is to import and none has a reason; on again, the frames are judged as before, and the
    /// photographer's own changes stay throughout. Kept for the next import.
    @Test func cullOffImportsEveryFrameAndOnAgainJudgesThemAsBefore() throws {
        let saved = UserDefaults.standard.data(forKey: ImportSettings.key)
        defer { UserDefaults.standard.set(saved, forKey: ImportSettings.key) }
        var review = Self.review()
        let judged = review.importCount
        #expect(judged < review.frames.count)
        review.toggle("DSC4.ARW")
        let mine = review.isKept("DSC4.ARW")
        review.judge(with: CullSettings(), culling: false)
        #expect(review.frames.allSatisfy { review.isKept($0.id) || $0.id == "DSC4.ARW" })
        #expect(review.isKept("DSC4.ARW") == mine)
        #expect(review.frames.allSatisfy { review.badge($0.id) == nil || review.isChanged($0.id) })
        review.judge(with: CullSettings(), culling: true)
        #expect(review.isKept("DSC4.ARW") == mine)

        var settings = ImportSettings()
        #expect(settings.isCulling)
        settings.isCulling = false
        let defaults = ScratchDefaults()
        settings.save(to: defaults)
        #expect(!ImportSettings(defaults: defaults).isCulling)
    }

    @Test func theRollIsNamedForItsFirstDayUntilRenamedAndItsFolderTakesTheName() {
        var review = Self.review()
        let day = ImportReview.defaultName(firstCapture: review.firstCaptureDate)
        #expect(review.name == day && review.folderName == day)
        review.name = "  Saturday market "
        #expect(review.folderName == "Saturday market")
        review.name = "a/b:c"
        #expect(review.folderName == "a-b-c")
        review.name = " .hidden"
        #expect(review.folderName == "hidden")
        review.name = "   "
        #expect(review.folderName == day)
        #expect(ImportReview.defaultName(firstCapture: Date(timeIntervalSince1970: 1_800_000_000)) == "2027-01-15")
    }

    enum SourceMount: CaseIterable {
        case unchanged, unmountedDuringEject, missing, replaced, replacedDuringImport, reportedUnmount, unidentified
    }

    @Test(arguments: SourceMount.allCases) func importNoticeOnlyEjectsItsSource(_ mount: SourceMount) async throws {
        try await Self.withCopy(frames: 1) { model, card, _ in
            model.importSettings.isCulling = false
            let source = card.volume.appendingPathComponent("DCIM/100MSDCF")
            let identity = Mutex<String?>(mount == .unidentified ? nil : "source")
            let ejected = Mutex<[URL]>([])
            let release = DispatchSemaphore(value: 0)
            let (started, signal) = AsyncStream<Void>.makeStream()
            model.importSourceVolume = { $0 == source ? card.volume : nil }
            model.importVolumeID = { url in url == card.volume ? identity.withLock { $0 } : nil }
            model.ejectVolume = { volume in
                ejected.withLock { $0.append(volume) }
                if mount == .unmountedDuringEject {
                    signal.yield(())
                    release.wait()
                }
            }
            model.startImport(folder: source)
            if mount == .replacedDuringImport { identity.withLock { $0 = "replacement" } }
            await model.importTask?.value
            try #require(model.importSession.review?.canCopy == true)
            model.startCopy()
            await model.importTask?.value
            let notice = try #require(model.importNotice)
            let roll = try #require(notice.roll)
            #expect((notice.ejectable != nil) == (mount != .unidentified))

            switch mount {
            case .unchanged, .unmountedDuringEject, .replacedDuringImport, .unidentified: break
            case .missing: identity.withLock { $0 = nil }
            case .replaced: identity.withLock { $0 = "replacement" }
            case .reportedUnmount:
                model.importCardRemoved(card.volume)
                #expect(model.importNotice?.ejectable == nil)
                // Even if the same disk has already come back, its old action is gone.
            }
            let work = model.ejectImportSource()
            if mount == .unmountedDuringEject {
                Task {
                    await work?.value
                    signal.finish()
                }
                for await _ in started {
                    model.importCardRemoved(card.volume)
                    #expect(model.importNotice?.ejectable == nil)
                    release.signal()
                    break
                }
            }
            await work?.value
            let succeeded = mount == .unchanged || mount == .unmountedDuringEject
            #expect(ejected.withLock { $0 } == (succeeded ? [card.volume] : []))
            if succeeded {
                #expect(model.importNotice == nil)
            } else {
                #expect(model.importNotice?.ejectable == nil)
                #expect(model.importNotice?.text == notice.text)
                #expect(model.importNotice?.roll == roll)
            }
        }
    }

    /// A folder chosen in the panel is imported as a card is: its frames are "left in the folder", its roll may be on its
    /// own disk, and the notice offers no eject for a folder on the startup disk.
    @Test func aFolderIsImportedAsACardIsIntoANewRoll() async throws {
        let saved = UserDefaults.standard.data(forKey: ImportSettings.key)
        defer { UserDefaults.standard.set(saved, forKey: ImportSettings.key) }
        try await Self.withCard(frames: 3) { model, card in
            let source = card.volume.appendingPathComponent("DCIM/100MSDCF")
            let parent = card.volume.deletingLastPathComponent().appendingPathComponent("Rolls", isDirectory: true)
            model.importSettings.destination = .folder(parent)
            model.importSettings.organization = .oneRoll
            model.importSettings.isCulling = false
            model.startImport(folder: source)
            await model.importTask?.value
            let review = try #require(model.importSession.review, "not reviewing: \(model.importSession)")
            #expect(review.isFolder && review.card.name == "100MSDCF" && review.importCount == 3)
            #expect(review.summary == "All 3 to import")
            #expect(ImportFilter.left.title(isFolder: true) == "Left in the folder")
            model.reviewImport { $0.toggle($0.frames[0].id) }
            #expect(model.importSession.review?.summary == "2 to import, 1 left in the folder")
            model.reviewImport { $0.name = "Market" }
            model.startCopy()
            _ = await Self.follow(model)
            let roll = parent.appendingPathComponent("Market", isDirectory: true)
            #expect(try FileManager.default.contentsOfDirectory(atPath: roll.path).sorted() == ["DSC00002.ARW", "DSC00003.ARW"])
            let entry = try #require(model.library.first)
            #expect(entry.name == "Market" && entry.origin == .imported && entry.source == "100MSDCF" && entry.frameCount == 2)
            let notice = try #require(model.importNotice)
            #expect(notice.isFolder && notice.ejectable == nil)
            #expect(notice.text == "2 frames imported into Market · 1 left in the folder")
            // A folder is not a card: nothing is offered for it, and the card's offer is as it was.
            #expect(!model.importsFolder && model.importedCards.isEmpty)
        }
    }

    /// The roll's folder may not be the folder the frames are in.
    @Test func aRollIsNeverMadeInTheFolderItsFramesAreIn() async throws {
        try await Self.withCard(frames: 1) { model, card in
            let source = card.volume.appendingPathComponent("DCIM/100MSDCF")
            let saved = UserDefaults.standard.data(forKey: ImportSettings.key)
            defer { UserDefaults.standard.set(saved, forKey: ImportSettings.key) }
            model.importSettings.destination = .folder(source.deletingLastPathComponent())
            model.importSettings.organization = .oneRoll
            model.importSettings.isCulling = false
            model.startImport(folder: source)
            await model.importTask?.value
            model.reviewImport { $0.name = "100MSDCF" }
            model.startCopy()
            #expect(model.importSession.review?.stop?.failure == "100MSDCF is the folder the frames are in: name the roll otherwise")
        }
    }

    @Test func theCopyAndItsEndsSayWhatTheSpecSays() {
        let folder = RollModel.argentPictures.appendingPathComponent("2026-10-24", isDirectory: true)
        #expect(ImportTopBar.copyingText(0, of: 15) == "Copying 1 of 15")
        #expect(ImportTopBar.copyingText(14, of: 15) == "Copying 15 of 15")
        #expect(ImportTopBar.copyingText(15, of: 15) == "Copying 15 of 15")
        #expect(ImportTopBar.openingText(folder) == "Opening 2026-10-24…")
        #expect(ImportTopBar.newText(15, of: 15) == "15 frames copied")
        #expect(ImportTopBar.newText(1, of: 1) == "1 frame copied")
        #expect(ImportTopBar.newText(11, of: 15) == "11 frames copied, 4 there already")
        #expect(ImportTopBar.newText(0, of: 15) == "All 15 frames were there already")
        #expect(ImportTopBar.newText(0, of: 1) == "The frame was there already")
        #expect(ImportTopBar.keptText(ImportedFrames(count: 1, folder: folder))
                == "1 frame is in ~/Pictures/Argent/2026-10-24 and stays there. Nothing on the card was changed.")
        #expect(ImportTopBar.keptText(ImportedFrames(count: 13, folder: folder))
                == "13 frames are in ~/Pictures/Argent/2026-10-24 and stay there. Nothing on the card was changed.")
        #expect(ImportTopBar.keptText(nil) == "Nothing was imported, and nothing on the card was changed.")
        let card = Card(volume: URL(fileURLWithPath: "/Volumes/Untitled"), name: "Untitled", rawCount: 24)
        #expect(RollModel.removedText(card) == "Card Untitled was removed")
        #expect(RollModel.removedText(card, isFolder: true) == "Untitled was removed")
        #expect(ImportTopBar.subtitle(.failed(card: card, message: "Card Untitled was removed")) == "Nothing imported")
        #expect(ImportTopBar.subtitle(.failed(card: card, message: "Card Untitled was removed", imported: ImportedFrames(count: 13, folder: folder)))
                == "13 frames in 2026-10-24")
    }

    #if DEBUG
    @Test func theDriveHookTimesACopyThatStops() {
        let review = Self.review()
        for end in [ImportSession.failed(card: review.card, message: "Card Untitled was removed"), .reviewing(review), .idle] {
            let trail = Automation.ImportTrail()
            #expect(!trail.keepsFollowing(end))
            #expect(trail.copySeconds != nil, "\(end)")
        }
    }

    @Test func theDriveHookReportsTheThreeCountsAndSetsTheFilterAndSwitch() async throws {
        try await Self.withCard(frames: 3) { model, card in
            let start = Date(timeIntervalSince1970: 1_800_000_000)
            let dates = (0..<3).map { start.addingTimeInterval(Double($0) * 10) }
            let matches = ["DSC0.ARW": AlreadyImportedMatch(rollID: UUID(), rollName: "Kyoto"),
                           "DSC1.ARW": AlreadyImportedMatch(rollID: UUID(), rollName: "Kyoto", state: .removed)]
            model.importSession = .reviewing(Self.review(dates: dates, alreadyImported: matches, isFolder: true, card: card))
            Automation.importReview("filter already", model: model)
            #expect(model.importSession.review?.shown.map(\.id) == ["DSC0.ARW"])
            let json = Data(Automation.importState(model).utf8)
            let state = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
            #expect(state["filter"] as? String == "already")
            #expect(state["toImport"] as? Int == 1 && state["left"] as? Int == 1 && state["alreadyInRoll"] as? Int == 1)
            Automation.importReview("already off", model: model)
            #expect(model.importSession.review?.shown.isEmpty == true)
            #expect(model.importSession.review?.importCount == 3)
        }
    }
    #endif

    @Test func importCopiesToADayInPicturesAsTheCamerasClockReadIt() throws {
        let late = try #require(ISO8601DateFormatter().date(from: "2026-11-11T23:30:00Z"))
        let review = Self.review(dates: [late.addingTimeInterval(3600), late])
        #expect(RollModel.picturesFolder(for: review) == RollModel.argentPictures.appendingPathComponent("2026-11-11", isDirectory: true))
        let home = try #require(getpwuid(getuid()).flatMap { String(validatingCString: $0.pointee.pw_dir) })
        #expect(RollModel.argentPictures.path == home + "/Pictures/Argent")
    }

    @Test func twoFramesToImportUnderOneNameAreNotCopied() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let inputs = ["DCIM/100MSDCF/DSC00001.ARW", "DCIM/101MSDCF/DSC00001.ARW"].enumerated().map { index, path in
            CullInput(path: path, captureDate: date.addingTimeInterval(Double(index)),
                      scores: PreviewScores(faceQuality: 0.5, aesthetics: 0.5, featurePrint: index == 0 ? [1, 0] : [0, 1]))
        }
        let card = Card(volume: URL(fileURLWithPath: "/Volumes/Untitled"), name: "Untitled", rawCount: 2)
        var review = ImportReview(card: card, frames: inputs, headers: [], settings: CullSettings())
        #expect(review.importCount == 2)
        #expect(review.clash == "DSC00001")
        #expect(!review.canCopy)
        #expect(ImportTopBar.subtitle(.reviewing(review)) == "Two frames to import are named DSC00001: leave one out")

        review.toggle("DCIM/101MSDCF/DSC00001.ARW")
        #expect(review.clash == nil)
        #expect(review.canCopy)
    }

    @Test func aChosenFolderRenamedSinceIsFoundUnderItsNewName() async throws {
        try await Self.withCopy(frames: 1) { model, card, folder in
            let parent = folder.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            model.setImportDestination(.folder(parent))
            let renamed = parent.deletingLastPathComponent().appendingPathComponent("Renamed")
            try FileManager.default.moveItem(at: parent, to: renamed)
            for run in ["found through its bookmark", "found again under the path Copy to took"] {
                try await Self.reviewKeepingEveryFrame(card, on: model)
                model.startCopy()
                _ = await Self.follow(model)
                #expect(model.library.first?.path == renamed.appendingPathComponent("2026-11-11").canonicalPath, "\(run)")
                let chosen: URL? = if case .folder(let chosen) = model.importSettings.destination { chosen } else { nil }
                #expect(chosen?.canonicalPath == renamed.canonicalPath, "\(run)")
            }
        }
    }

    @discardableResult
    private static func reviewKeepingEveryFrame(_ card: Card, on model: RollModel) async throws -> ImportReview {
        model.startImport(card)
        await model.importTask?.value
        let review = try #require(model.importSession.review, "not reviewing: \(model.importSession)")
        for frame in review.frames where !review.isKept(frame.id) { model.reviewImport { $0.toggle(frame.id) } }
        return try #require(model.importSession.review)
    }

    private static func follow(_ model: RollModel) async -> [ImportSession] {
        var states = [model.importSession]
        let limit = ContinuousClock.now + .seconds(60)
        following: while ContinuousClock.now < limit {
            await Task.yield()
            let state = model.importSession
            if states.last != state { states.append(state) }
            switch state {
            case .scanning, .copying, .finished: continue
            case .idle, .reviewing, .failed: break following
            }
        }
        if let restore = model.manualRestoreTask { await restore.value }
        return states
    }

    @Test(arguments: [
        (AlreadyImportedMatch.State.inRoll, ImportBadge.alreadyInRoll, "Already in a roll", "film.stack",
         "Already in Kyoto", "In Kyoto", "already in Kyoto"),
        (.notConnected, .alreadyInRoll, "Already in a roll", "film.stack",
         "Imported into Kyoto, which is not connected", "Imported into Kyoto, which is not connected", "imported into Kyoto, not connected"),
        (.removed, .removedFromRoll, "Removed from a roll", "trash",
         "Removed from Kyoto", "Removed from Kyoto", "removed from Kyoto"),
    ])
    func aMatchKeepsItsMarkInEveryCellState(_ state: AlreadyImportedMatch.State, _ badge: ImportBadge, _ badgeText: String,
                                          _ symbol: String, _ help: String, _ glyphHelp: String, _ spoken: String) throws {
        let match = AlreadyImportedMatch(rollID: UUID(), rollName: "Kyoto", state: state)
        let id = "DSC0.ARW"
        var review = Self.review(dates: [Date(timeIntervalSince1970: 1_800_000_000)], alreadyImported: [id: match])
        let left = try #require(Self.cellInputs(id, in: review))
        #expect(left.badge == badge && left.badge?.text == badgeText && left.badge?.symbol == symbol)
        #expect(left.match == match && left.match.map(ImportCell.glyphHelp) == glyphHelp)
        #expect(ImportCell.helpText(left) == "\(help). Click to import it again.")
        #expect(ImportCell.accessibilityText(left) == "DSC0, left on the card, \(spoken)")

        review.toggle(id)
        let changed = try #require(Self.cellInputs(id, in: review))
        #expect(changed.badge == .changedToImport && changed.match == match)
        #expect(ImportCell.helpText(changed) == "To import. \(help). Click to leave it on the card.")
        #expect(ImportCell.accessibilityText(changed) == "DSC0, to import, changed, \(spoken)")

        review.setLeavesAlreadyInRoll(false)
        let kept = try #require(Self.cellInputs(id, in: review))
        #expect(kept.badge == nil && kept.match == match)
        #expect(ImportCell.helpText(kept) == "To import. \(help). Click to leave it on the card.")
        #expect(ImportCell.accessibilityText(kept) == "DSC0, to import, \(spoken)")

        review.toggle(id)
        let changedToLeft = try #require(Self.cellInputs(id, in: review))
        #expect(changedToLeft.badge == .changedToLeft(place: "on the card") && changedToLeft.match == match)
        #expect(ImportCell.helpText(changedToLeft) == "\(help). Click to import it again.")
        #expect(ImportCell.accessibilityText(changedToLeft) == "DSC0, left on the card, changed, \(spoken)")
    }

    @Test func matchMarksAreDrawnAndReusedAtTheSmallestCellWidth() throws {
        for state in [AlreadyImportedMatch.State.inRoll, .removed] {
            let match = AlreadyImportedMatch(rollID: UUID(), rollName: "Kyoto", state: state)
            let otherRoll = AlreadyImportedMatch(rollID: UUID(), rollName: "Osaka", state: state)
            let glyph = try #require(ImportBadgeImage.glyph(match, scale: 2))
            let glyphAgain = try #require(ImportBadgeImage.glyph(otherRoll, scale: 2))
            #expect(glyph === glyphAgain)
            #expect(glyph.width == 24 && glyph.height == 24)
            let pixels = try #require(glyph.dataProvider?.data) as Data
            #expect(pixels.contains(where: { $0 != 0 }))
            let limit = Metrics.thumbnailWidths[0] - 16
            let badge = ImportBadge(match: match)
            let pill = try #require(ImportBadgeImage.image(badge, limit: limit, scale: 2))
            let pillAgain = try #require(ImportBadgeImage.image(badge, limit: limit, scale: 2))
            #expect(pill === pillAgain)
            #expect(CGFloat(pill.width) / 2 <= limit)
        }
    }

    @Test func theThreePlacesPartitionTheGridThroughClicksAndSwitchChanges() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let dates = (0..<5).map { start.addingTimeInterval(Double($0) * 10) }
        let matches = ["DSC0.ARW", "DSC1.ARW", "DSC2.ARW"].enumerated().reduce(into: [String: AlreadyImportedMatch]()) {
            $0[$1.element] = AlreadyImportedMatch(rollID: UUID(), rollName: "Kyoto", state: [.inRoll, .notConnected, .removed][$1.offset])
        }
        var review = Self.review(dates: dates, alreadyImported: matches)
        #expect(review.selection == "DSC3.ARW" && review.selected == ["DSC3.ARW"])
        #expect(review.summary == "2 to import, 1 left on the card, 2 already in a roll")
        #expect(review.tallyText == "2 to import · 1 left on the card · 2 already in a roll")
        #expect(review.filters == ImportFilter.allCases)
        review.show(.left)
        #expect(review.shown.map(\.id) == ["DSC2.ARW"])
        review.show(.alreadyInRoll)
        #expect(review.shown.map(\.id) == ["DSC0.ARW", "DSC1.ARW"])
        review.click("DSC0.ARW", .alone)
        #expect(review.shown.map(\.id) == ["DSC0.ARW", "DSC1.ARW"])
        #expect(review.importCount == 3 && review.count(.left) == 1 && review.count(.alreadyInRoll) == 1)
        review.show(.toImport)
        #expect(review.shown.map(\.id) == ["DSC0.ARW", "DSC3.ARW", "DSC4.ARW"])
        review.setLeavesAlreadyInRoll(false)
        #expect(review.shown == review.frames && review.importCount == 5)
        #expect(review.count(.left) == 0 && review.count(.alreadyInRoll) == 0)
        #expect(review.filters == [.all, .toImport, .left])
        review.show(.alreadyInRoll)
        #expect(review.shown.isEmpty && review.filters == ImportFilter.allCases)
        review.setLeavesAlreadyInRoll(true)
        #expect(review.shown.map(\.id) == ["DSC1.ARW"])
        #expect(review.summary == "3 to import, 1 left on the card, 1 already in a roll")
    }

    @Test func theReviewSwitchReachesTheOpenReviewAndStartsOnAgain() async throws {
        try await Self.withCopy(frames: 2) { model, card, _ in
            try await Self.reviewKeepingEveryFrame(card, on: model)
            model.startCopy()
            await model.importTask?.value
            model.importSettings.isCulling = false
            model.startImport(card)
            await model.importTask?.value
            #expect(model.importSession.review?.leavesAlreadyInRoll == true)
            model.reviewImport { $0.show(.toImport) }
            #expect(model.importSession.review?.shown.isEmpty == true)
            model.setLeavesAlreadyInRoll(false)
            #expect(model.importSession.review?.leavesAlreadyInRoll == false)
            #expect(model.importSession.review?.shown.count == 2)
            model.resetImportCull()
            #expect(model.importSession.review?.leavesAlreadyInRoll == false)
            model.closeImport()

            model.startImport(card)
            await model.importTask?.value
            #expect(model.importSession.review?.leavesAlreadyInRoll == true)
            #expect(model.importSession.review?.importCount == 0)
        }
    }

    @Test func theFirstUnmatchedFrameIsRevealedWhenTheGridOpens() async throws {
        try await Self.withCard(frames: 1) { model, card in
            let start = Date(timeIntervalSince1970: 1_800_000_000)
            let match = AlreadyImportedMatch(rollID: UUID(), rollName: "Kyoto")
            let dates = (0..<12).map { start.addingTimeInterval(Double($0) * 10) }
            let matches = Dictionary(uniqueKeysWithValues: (0..<11).map { ("DSC\($0).ARW", match) })
            let review = Self.review(dates: dates, alreadyImported: matches, isFolder: true, card: card)
            #expect(review.selection == "DSC11.ARW")
            model.importSession = .reviewing(review)
            let (window, host) = ContextMenuTests.window(ImportReviewPage().environment(model), size: NSSize(width: 420, height: 300))
            defer { window.close() }
            @MainActor func collection(in view: NSView) -> NSCollectionView? {
                (view as? NSCollectionView) ?? view.subviews.lazy.compactMap(collection(in:)).first
            }
            for _ in 0..<40 {
                ContextMenuTests.settle(host, turns: 1)
                if let item = collection(in: host)?.item(at: IndexPath(item: 11, section: 0)) as? ImportItem,
                   item.inputs?.isActive == true { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            let sheet = try #require(collection(in: host))
            let index = IndexPath(item: 11, section: 0)
            #expect(sheet.indexPathsForVisibleItems().contains(index))
            #expect((sheet.item(at: index) as? ImportItem)?.inputs?.isSelected == true)
        }
    }

    @Test func theDefaultNamePrefersNewFramesAndFollowsClicksUntilTyped() {
        let older = Date(timeIntervalSince1970: 1_800_000_000) // 2027-01-15
        let newer = older.addingTimeInterval(3 * 86_400)      // 2027-01-18
        let match = AlreadyImportedMatch(rollID: UUID(), rollName: "Kyoto")
        var review = Self.review(dates: [older, newer], alreadyImported: ["DSC0.ARW": match])

        func expectNames(_ name: String, _ defaultName: String, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(review.name == name, sourceLocation: sourceLocation)
            #expect(review.defaultName == defaultName && review.folderName == (name.isEmpty ? defaultName : name),
                    sourceLocation: sourceLocation)
        }
        expectNames("2027-01-18", "2027-01-18")
        review.toggle("DSC0.ARW")
        expectNames("2027-01-18", "2027-01-18")
        review.toggle("DSC1.ARW")
        expectNames("2027-01-15", "2027-01-15")
        review.toggle("DSC0.ARW")
        expectNames("2027-01-15", "2027-01-15")
        review.name = "Market"
        review.toggle("DSC1.ARW")
        expectNames("Market", "2027-01-18")
        review.name = ""
        expectNames("", "2027-01-18")
        review.toggle("DSC1.ARW")
        expectNames("", "2027-01-15")
    }

    @Test func aFinishedNoticeCountsTheFramesInAllThreePlaces() async throws {
        try await Self.withCopy(frames: 4) { model, card, folder in
            model.importSettings.isCulling = false
            let first = try await Self.reviewKeepingEveryFrame(card, on: model)
            model.reviewImport { $0.setKept(false, for: first.frames.suffix(2).map(\.id)) }
            model.startCopy()
            await model.importTask?.value

            model.startImport(card)
            await model.importTask?.value
            let second = try #require(model.importSession.review)
            #expect(second.summary == "2 to import, 2 already in a roll")
            #expect(ImportPanel.joiningRollLine(at: folder, in: model.library) == "These frames join the roll 2026-11-11.")
            let otherFolder = folder.deletingLastPathComponent().appendingPathComponent("Another").appendingPathComponent(folder.lastPathComponent)
            #expect(ImportPanel.joiningRollLine(at: otherFolder, in: model.library) == nil)
            model.reviewImport { $0.toggle(second.frames[3].id) }
            model.startCopy()
            await model.importTask?.value
            let notice = try #require(model.importNotice)
            #expect(notice.copied == 1 && notice.left == 1 && notice.alreadyInRoll == 2)
            #expect(notice.text == "1 frame imported into 2026-11-11 · 1 left on the card · 2 already in a roll")
        }
    }

    @Test func aReviewWithNothingNewClosesWithoutOfferingTheCardAgain() async throws {
        try await Self.withCopy(frames: 3) { model, card, _ in
            try await Self.reviewKeepingEveryFrame(card, on: model)
            model.startCopy()
            await model.importTask?.value
            model.importedCards.remove(card.volume.canonicalPath)
            #expect(model.offeredCard == card)
            model.startImport(card)
            await model.importTask?.value
            let review = try #require(model.importSession.review)
            #expect(review.summary == "All 3 frames are already in a roll")
            #expect(review.nothingNewText == "All 3 frames are already in a roll.")
            #expect(ImportTopBar.importTitle(.reviewing(review)) == "Nothing to import" && !review.canCopy)
            #expect(ImportTopBar.importHelp(review, destination: .pictures) == "Every frame is already in a roll. Click a frame to import it again.")
            model.closeImport()
            #expect(model.importSession == .idle && model.offeredCard == nil)
            #expect(model.menuState.card == card.name && model.menuState.canImportCard)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func ejectFromTheReviewClosesItAndOnlyEjectsItsSource(isFolder: Bool, replaced: Bool) async throws {
        try await Self.withCopy(frames: 1) { model, card, _ in
            try await Self.reviewKeepingEveryFrame(card, on: model)
            model.startCopy()
            await model.importTask?.value
            let identity = Mutex("source")
            let ejected = Mutex<[URL]>([])
            model.importSourceVolume = { _ in card.volume }
            model.importVolumeID = { _ in identity.withLock { $0 } }
            model.ejectVolume = { volume in ejected.withLock { $0.append(volume) } }
            if isFolder {
                model.startImport(folder: card.volume.appendingPathComponent("DCIM/100MSDCF"))
            } else {
                model.startImport(card)
            }
            await model.importTask?.value
            let review = try #require(model.importSession.review)
            #expect(review.summary == "The frame is already in a roll")
            #expect(review.nothingNewText == "The frame is already in a roll.")
            if replaced { identity.withLock { $0 = "replacement" } }
            let eject = try #require(model.ejectReviewedSource())
            #expect(model.importSession == .idle)
            await eject.value
            #expect(ejected.withLock { $0 } == (replaced ? [] : [card.volume]))
        }
    }

    @Test func thePanelExplainsMatchesAndRecordReadIssues() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let dates = [start, start.addingTimeInterval(10)]
        let connected = AlreadyImportedMatch(rollID: UUID(), rollName: "Kyoto")
        let removed = AlreadyImportedMatch(rollID: UUID(), rollName: "Kyoto", state: .removed)
        var mixed = Self.review(dates: dates, alreadyImported: ["DSC0.ARW": connected, "DSC1.ARW": removed],
                                isFolder: true, recordIssue: .laterVersion)
        #expect(mixed.nothingNewText == "Every frame is already in a roll or was removed from one.")
        #expect(ImportPanel.matchText(mixed) == "1 frame is already in a roll and 1 was removed from one. They stay in the folder.")
        #expect(mixed.recordIssue.map(ImportPanel.recordIssueText)
                == "A later version of Argent wrote the record of imports, and this one leaves it as it is. Frames in a roll that is not connected show as new.")
        mixed.setLeavesAlreadyInRoll(false)
        #expect(ImportPanel.matchText(mixed) == "1 frame is already in a roll and 1 was removed from one. Import copies them again.")

        let removedOnly = Self.review(dates: [start], alreadyImported: ["DSC0.ARW": removed], recordIssue: .damaged)
        #expect(ImportPanel.matchText(removedOnly) == "1 frame was removed from a roll, and stays on the card.")
        #expect(removedOnly.recordIssue.map(ImportPanel.recordIssueText)
                == "Argent could not read its record of imports and began a new one. Frames in a roll that is not connected show as new.")

        var connectedOnly = Self.review(dates: [start], alreadyImported: ["DSC0.ARW": connected])
        #expect(ImportPanel.matchText(connectedOnly) == "1 frame is already in a roll, and stays on the card.")
        connectedOnly.setLeavesAlreadyInRoll(false)
        #expect(ImportPanel.matchText(connectedOnly) == "1 frame is already in a roll, and Import copies it again.")

        var ordinary = Self.review(dates: dates)
        #expect(ImportPanel.matchText(ordinary) == "None of these frames is in a roll yet.")
        ordinary.setKept(false, for: ordinary.frames.map(\.id))
        #expect(ordinary.nothingNewText == nil)
        #expect(ImportTopBar.importHelp(ordinary, destination: .pictures) == "No frame is to import. Click a frame to import it.")
    }

    @Test func importedFramesAreRecordedAndLeftOnRescanUntilTheRollIsRemoved() async throws {
        try await Self.withCopy(frames: 3) { model, card, _ in
            model.importSettings.isCulling = false
            model.startImport(card)
            await model.importTask?.value
            #expect(model.importSession.review?.importCount == 3)

            model.startCopy()
            await model.importTask?.value
            #expect(model.importSession == .idle)
            #expect(model.importHistory.count == 3)
            let entry = try #require(model.library.first)

            // Re-scanning the same card flags all 3 frames as already imported.
            model.startImport(card)
            await model.importTask?.value
            let second = try #require(model.importSession.review)
            #expect(second.count(.alreadyInRoll) == 3 && second.importCount == 0 && !second.canCopy)
            model.closeImport()

            // Removing the roll from the library clears its history and lets the card import again.
            model.removeLibraryRoll(id: entry.id)
            #expect(model.importHistory.count == 0)
            model.startImport(card)
            await model.importTask?.value
            let third = try #require(model.importSession.review)
            #expect(third.alreadyImported.isEmpty && third.importCount == 3)
        }
    }

    @Test func organizingByDayGroupsFramesByCameraClockDayAndResolvesCrossDayNameClashes() throws {
        let day1Late = try #require(ISO8601DateFormatter().date(from: "2026-12-02T23:30:00Z"))
        let day2Early = try #require(ISO8601DateFormatter().date(from: "2026-12-03T00:15:00Z"))
        let day2Later = try #require(ISO8601DateFormatter().date(from: "2026-12-03T09:00:00Z"))
        let inputs = [
            CullInput(path: "DCIM/101MSDCF/DSC00001.ARW", captureDate: day2Early,
                      scores: PreviewScores(faceQuality: 0.5, aesthetics: 0.5, featurePrint: [1, 0, 0])),
            CullInput(path: "DCIM/100MSDCF/DSC00001.ARW", captureDate: day1Late,
                      scores: PreviewScores(faceQuality: 0.5, aesthetics: 0.5, featurePrint: [0, 1, 0])),
            CullInput(path: "DCIM/101MSDCF/DSC00002.ARW", captureDate: day2Later,
                      scores: PreviewScores(faceQuality: 0.5, aesthetics: 0.5, featurePrint: [0, 0, 1])),
        ]
        let card = Card(volume: URL(fileURLWithPath: "/Volumes/Untitled"), name: "Untitled", rawCount: inputs.count)
        let review = ImportReview(card: card, frames: inputs, headers: [], settings: CullSettings(), culling: false)

        // In one-roll mode, two DSC00001.ARW files from different folders clash.
        #expect(review.clash(organization: .oneRoll) == "DSC00001")
        #expect(!review.canCopy(organization: .oneRoll))
        #expect(ImportTopBar.subtitle(.reviewing(review), organization: .oneRoll) == "Two frames to import are named DSC00001: leave one out")

        // In by-day mode, they land in different dated folders so there is no clash.
        #expect(review.clash(organization: .byDay) == nil)
        #expect(review.canCopy(organization: .byDay))
        let batches = review.batches(organization: .byDay)
        #expect(batches.map(\.folderName) == ["2026-12-02", "2026-12-03"])
        #expect(batches[0].frames.map(\.id) == ["DCIM/100MSDCF/DSC00001.ARW"])
        #expect(batches[1].frames.map(\.id) == ["DCIM/101MSDCF/DSC00001.ARW", "DCIM/101MSDCF/DSC00002.ARW"])
        #expect(ImportTopBar.subtitle(.reviewing(review), organization: .byDay) == "All 3 to import")
        #expect(ImportTopBar.importHelp(review, destination: .pictures, organization: .byDay)
                == "Copy the frames to import into 2 dated rolls in ~/Pictures/Argent. Return.")

        // Two frames with the same name on the same day still clash in by-day mode.
        let sameDayClash = [
            CullInput(path: "DCIM/100MSDCF/DSC00001.ARW", captureDate: day2Early, scores: nil),
            CullInput(path: "DCIM/101MSDCF/DSC00001.ARW", captureDate: day2Later, scores: nil),
        ]
        let clashingReview = ImportReview(card: card, frames: sameDayClash, headers: [], settings: CullSettings(), culling: false)
        #expect(clashingReview.clash(organization: .byDay) == "DSC00001")
        #expect(!clashingReview.canCopy(organization: .byDay))

        // Frames without an EXIF capture date fall back to today's local day.
        let undated = [
            CullInput(path: "DCIM/100MSDCF/DSC00001.ARW", captureDate: day1Late, scores: nil),
            CullInput(path: "DCIM/100MSDCF/DSC00002.ARW", captureDate: nil, scores: nil),
        ]
        let undatedReview = ImportReview(card: card, frames: undated, headers: [], settings: CullSettings(), culling: false)
        let today = ImportReview.dayName(for: nil)
        let undatedBatches = undatedReview.batches(organization: .byDay)
        #expect(undatedBatches.map(\.folderName) == ["2026-12-02", today].sorted())
    }

    @Test func organizingByDayRefusesToWriteIntoTheSourceFolderItself() async throws {
        let captures = ["2026:12:02 10:00:00", "2026:12:03 10:00:00"]
        try await Self.withMultiDayCopy(captures: captures) { model, card, _ in
            let source = card.volume.deletingLastPathComponent().appendingPathComponent("2026-12-03", isDirectory: true)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            for name in ["DSC00001.ARW", "DSC00002.ARW"] {
                try FileManager.default.copyItem(at: card.volume.appendingPathComponent("DCIM/100MSDCF/\(name)"),
                                                 to: source.appendingPathComponent(name))
            }
            model.importSettings.destination = .folder(source.deletingLastPathComponent())
            model.importSettings.organization = .byDay
            model.importSettings.isCulling = false
            model.startImport(folder: source)
            await model.importTask?.value
            model.startCopy()
            #expect(model.importSession.review?.stop?.failure == "2026-12-03 is the folder the frames are in: choose another folder in Copy to")
        }
    }

    @Test func organizingByDayCopiesIntoSeparateDatedRollsAndTracksEachInHistory() async throws {
        let captures = [
            "2026:12:02 18:10:00",
            "2026:12:02 23:45:00",
            "2026:12:03 08:05:00",
            "2026:12:04 14:20:00",
            "2026:12:04 14:25:00",
        ]
        try await Self.withMultiDayCopy(captures: captures) { model, card, parent in
            model.importSettings.organization = .byDay
            model.importSettings.isCulling = false
            model.startImport(card)
            await model.importTask?.value
            let review = try #require(model.importSession.review)
            #expect(review.batches(organization: .byDay).map(\.folderName) == ["2026-12-02", "2026-12-03", "2026-12-04"])

            model.startCopy()
            _ = await Self.follow(model)

            let day2 = parent.appendingPathComponent("2026-12-02", isDirectory: true)
            let day3 = parent.appendingPathComponent("2026-12-03", isDirectory: true)
            let day4 = parent.appendingPathComponent("2026-12-04", isDirectory: true)
            #expect(try FileManager.default.contentsOfDirectory(atPath: day2.path).sorted() == ["DSC00001.ARW", "DSC00002.ARW"])
            #expect(try FileManager.default.contentsOfDirectory(atPath: day3.path).sorted() == ["DSC00003.ARW"])
            #expect(try FileManager.default.contentsOfDirectory(atPath: day4.path).sorted() == ["DSC00004.ARW", "DSC00005.ARW"])

            #expect(model.library.count == 3)
            let byName = Dictionary(uniqueKeysWithValues: model.library.map { ($0.name, $0) })
            #expect(byName["2026-12-02"]?.frameCount == 2 && byName["2026-12-02"]?.path == day2.canonicalPath)
            #expect(byName["2026-12-03"]?.frameCount == 1 && byName["2026-12-03"]?.path == day3.canonicalPath)
            #expect(byName["2026-12-04"]?.frameCount == 2 && byName["2026-12-04"]?.path == day4.canonicalPath)

            let notice = try #require(model.importNotice)
            #expect(notice.roll == nil && notice.rollCount == 3 && notice.copied == 5)
            #expect(notice.text == "5 frames imported into 3 rolls")
            #expect(model.importPendingRolls.isEmpty)

            // Re-scanning marks every frame as already in its respective dated roll.
            model.startImport(card)
            await model.importTask?.value
            let rescan = try #require(model.importSession.review)
            #expect(rescan.count(.alreadyInRoll) == 5 && rescan.importCount == 0)
            #expect(rescan.alreadyImported["DCIM/100MSDCF/DSC00001.ARW"]?.rollName == "2026-12-02")
            #expect(rescan.alreadyImported["DCIM/100MSDCF/DSC00003.ARW"]?.rollName == "2026-12-03")
            #expect(rescan.alreadyImported["DCIM/100MSDCF/DSC00005.ARW"]?.rollName == "2026-12-04")
            #expect(ImportPanel.joiningRollsLine(at: [day2, day3, day4], in: model.library) == "Matching frames join 3 existing rolls.")
            #expect(ImportPanel.joiningRollsLine(at: [day2, parent.appendingPathComponent("2026-12-05")], in: model.library)
                    == "Matching frames join the roll 2026-12-02.")
        }
    }

    @Test func aMultiDayCopyStoppedMidWayRecordsLandedRollsAndResumesCleanly() async throws {
        let captures = [
            "2026:12:02 10:00:00",
            "2026:12:02 10:01:00",
            "2026:12:03 10:00:00",
            "2026:12:03 10:01:00",
            "2026:12:04 10:00:00",
        ]
        try await Self.withMultiDayCopy(captures: captures) { model, card, parent in
            model.importSettings.organization = .byDay
            model.importSettings.isCulling = false
            // Place a conflicting file in the second day's folder so day 1 finishes, one frame of day 2 lands, and day 2 stops.
            let day3 = parent.appendingPathComponent("2026-12-03", isDirectory: true)
            try FileManager.default.createDirectory(at: day3, withIntermediateDirectories: true)
            let conflict = day3.appendingPathComponent("DSC00004.ARW")
            try Data("conflict".utf8).write(to: conflict)

            model.startImport(card)
            await model.importTask?.value
            model.startCopy()
            await model.importTask?.value

            let stopped = try #require(model.importSession.review?.stop)
            #expect(stopped.imported == ImportedFrames(count: 3, folder: parent, folderCount: 2))
            let expectedFailure = "\(DevelopStatusText.abbreviated(day3)) already holds a different DSC00004.ARW: move it away, then import again"
            #expect(stopped.failure == expectedFailure)
            #expect(stopped.text == expectedFailure + ". 3 frames are in 2 rolls already, and Import copies only the rest")
            #expect(ImportTopBar.keptText(stopped.imported)
                    == "3 frames are in 2 rolls in \(DevelopStatusText.abbreviated(parent)) and stay there. Nothing on the card was changed.")
            #expect(ImportTopBar.subtitle(.failed(card: card, message: "Card Untitled was removed", imported: stopped.imported))
                    == "3 frames in 2 rolls")
            #expect(Set(model.library.map(\.name)) == ["2026-12-02", "2026-12-03"])

            // Clear the conflict and resume: day 1 and the landed frame of day 2 converge, day 2 finishes, day 3 copies.
            try FileManager.default.removeItem(at: conflict)
            model.startCopy()
            _ = await Self.follow(model)
            #expect(Set(model.library.map(\.name)) == ["2026-12-02", "2026-12-03", "2026-12-04"])
            let byName = Dictionary(uniqueKeysWithValues: model.library.map { ($0.name, $0) })
            #expect(byName["2026-12-02"]?.frameCount == 2)
            #expect(byName["2026-12-03"]?.frameCount == 2)
            #expect(byName["2026-12-04"]?.frameCount == 1)
            #expect(model.importNotice?.text == "5 frames imported into 3 rolls")
        }
    }

    @Test func switchingOrganizationAfterAPartialByDayCopySkipsAlreadyLandedFrames() async throws {
        let captures = [
            "2026:12:02 10:00:00",
            "2026:12:02 10:01:00",
            "2026:12:03 10:00:00",
            "2026:12:03 10:01:00",
        ]
        try await Self.withMultiDayCopy(captures: captures) { model, card, parent in
            model.importSettings.organization = .byDay
            model.importSettings.isCulling = false
            let copy = model.keeperCopy
            // Pause right as day 2 begins so cancelling leaves day 1 completely landed and day 2 uncopied.
            model.keeperCopy = { raws, folder, progress in
                if folder.lastPathComponent == "2026-12-03" {
                    try await Task.sleep(for: .seconds(60))
                }
                return try await copy(raws, folder, progress)
            }

            model.startImport(card)
            await model.importTask?.value
            model.startCopy()
            let task = model.importTask
            await Self.copied(atLeast: 2, by: model)
            model.cancelCopy()
            await task?.value

            let day2 = parent.appendingPathComponent("2026-12-02", isDirectory: true)
            #expect(try FileManager.default.contentsOfDirectory(atPath: day2.path).sorted() == ["DSC00001.ARW", "DSC00002.ARW"])
            #expect(model.importSession.review?.stop?.imported == ImportedFrames(count: 2, folder: day2, folderCount: 1))

            // Switch to One roll named "Trip": day 1's landed frames are skipped so only day 2's frames copy into Trip.
            model.keeperCopy = copy
            model.importSettings.organization = .oneRoll
            model.reviewImport { $0.name = "Trip" }
            let review = try #require(model.importSession.review)
            let batches = review.batches(organization: .oneRoll, in: parent)
            #expect(batches.count == 1 && batches[0].folderName == "Trip")
            #expect(batches[0].frames.map(\.name) == ["DSC00003", "DSC00004"])
            #expect(ImportTopBar.importTitle(model.importSession, organization: .oneRoll, destination: .folder(parent)) == "Import 2 frames")

            model.startCopy()
            _ = await Self.follow(model)

            let trip = parent.appendingPathComponent("Trip", isDirectory: true)
            #expect(try FileManager.default.contentsOfDirectory(atPath: day2.path).sorted() == ["DSC00001.ARW", "DSC00002.ARW"])
            #expect(try FileManager.default.contentsOfDirectory(atPath: trip.path).sorted() == ["DSC00003.ARW", "DSC00004.ARW"])
            let byName = Dictionary(uniqueKeysWithValues: model.library.map { ($0.name, $0) })
            #expect(Set(byName.keys) == ["2026-12-02", "Trip"])
            #expect(byName["2026-12-02"]?.frameCount == 2)
            #expect(byName["Trip"]?.frameCount == 2)
            #expect(model.importNotice?.text == "2 frames imported into Trip")
        }
    }

    @Test func aMultiDayImportUpdatingTheOpenRollOffersReloadRoll() async throws {
        try await Self.withMultiDayCopy(captures: ["2026:12:02 10:00:00"]) { model, card, parent in
            model.importSettings.organization = .byDay
            model.importSettings.isCulling = false
            model.startImport(card)
            await model.importTask?.value
            model.startCopy()
            _ = await Self.follow(model)

            let day2Entry = try #require(model.library.first { $0.name == "2026-12-02" })
            model.openLibraryRoll(id: day2Entry.id)
            for _ in 0..<500 where model.roll == nil || model.isScanning { try await Task.sleep(for: .milliseconds(10)) }
            #expect(model.roll?.frames.map(\.url.lastPathComponent) == ["DSC00001.ARW"])

            // Add another frame on Dec 2 and one on Dec 3 to the card, then import both days.
            let dcim = card.volume.appendingPathComponent("DCIM/100MSDCF", isDirectory: true)
            try Data(Self.previewARW(captured: "2026:12:02 11:00:00", shade: 0.4))
                .write(to: dcim.appendingPathComponent("DSC00002.ARW"))
            try Data(Self.previewARW(captured: "2026:12:03 09:00:00", shade: 0.8))
                .write(to: dcim.appendingPathComponent("DSC00003.ARW"))
            let updatedCard = Card(volume: card.volume, name: card.name, rawCount: 3)

            model.startImport(updatedCard)
            await model.importTask?.value
            model.startCopy()
            _ = await Self.follow(model)

            // The open roll stays untouched until Reload roll is invoked, while the aggregate notice keeps Reload roll available.
            #expect(model.roll?.frames.map(\.url.lastPathComponent) == ["DSC00001.ARW"])
            let notice = try #require(model.importNotice)
            #expect(notice.rollCount == 2 && notice.roll == day2Entry.id)
            #expect(notice.text == "2 frames imported into 2 rolls · 1 already in a roll")
            #expect(model.importNoticeIsOpenRoll)
            #expect(FileManager.default.fileExists(atPath: parent.appendingPathComponent("2026-12-03/DSC00003.ARW").path))

            // Reload roll rescans the open roll so the newly imported Dec 2 frame appears.
            model.openImportedRoll()
            for _ in 0..<500 where model.roll?.frames.count != 2 || model.isScanning { try await Task.sleep(for: .milliseconds(10)) }
            #expect(model.importNotice == nil)
            #expect(model.roll?.frames.map(\.url.lastPathComponent) == ["DSC00001.ARW", "DSC00002.ARW"])
        }
    }

    private static func copied(atLeast count: Int, by model: RollModel) async {
        let limit = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < limit {
            if case .copying(_, _, let done, _) = model.importSession, done >= count { return }
            await Task.yield()
        }
    }

    private static func holding(at name: String, _ copy: @escaping CopyKeepers) -> CopyKeepers {
        { raws, folder, progress in
            try await copy(raws, folder) { raw, outcome in
                await progress(raw, outcome)
                if raw.lastPathComponent == name { try? await Task.sleep(for: .seconds(60)) }
            }
        }
    }

    private static func withCopy(frames: Int, _ body: (RollModel, Card, URL) async throws -> Void) async throws {
        let saved = UserDefaults.standard.data(forKey: ImportSettings.key)
        defer { UserDefaults.standard.set(saved, forKey: ImportSettings.key) }
        try await withCard(frames: frames) { model, card in
            // Import makes the roll's folder, named for its first frame's day, in the folder chosen.
            let parent = card.volume.deletingLastPathComponent().appendingPathComponent("Imported", isDirectory: true)
            model.importSettings.destination = .folder(parent)
            model.importSettings.organization = .oneRoll
            model.importSettings.isCulling = true
            model.keeperCopy = { try await KeeperCopy.run($0, to: $1, refusing: [], progress: $2) }
            try await body(model, card, parent.appendingPathComponent("2026-11-11", isDirectory: true))
        }
    }

    private static func review(isFolder: Bool = false) -> ImportReview {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func input(_ number: Int, seconds: Double, face: Double?, aesthetics: Double = 0.5, print: [Float]) -> CullInput {
            CullInput(path: "DSC\(number).ARW", captureDate: start.addingTimeInterval(seconds),
                      scores: PreviewScores(faceQuality: face, aesthetics: aesthetics, featurePrint: print))
        }
        let inputs = [
            input(1, seconds: 0, face: 0.5, aesthetics: -0.1, print: [1, 0, 0, 0]),
            input(2, seconds: 10, face: 0.5, print: [0, 1, 0, 0]),
            input(3, seconds: 20, face: 0.25, print: [0, 0, 1, 0]),
            input(4, seconds: 30, face: 0.6, print: [0, 0, 0, 1]),
            input(5, seconds: 30.1, face: 0.5, print: [0, 0, 0.1, 1]),
            input(6, seconds: 40, face: nil, print: [1, 1, 0, 0]),
        ]
        let card = Card(volume: URL(fileURLWithPath: "/Volumes/Untitled"), name: "Untitled", rawCount: inputs.count)
        return ImportReview(card: card, frames: inputs, headers: [], settings: CullSettings(), isFolder: isFolder)
    }

    private static func cellText(_ id: ImportFrame.ID, in review: ImportReview) -> String? {
        cellInputs(id, in: review).map(ImportCell.accessibilityText)
    }

    private static func cellInputs(_ id: ImportFrame.ID, in review: ImportReview) -> ImportCellInputs? {
        review.frames.first { $0.id == id }.map { ImportCellInputs(frame: $0, review: review, width: 160) }
    }

    private static func review(dates: [Date], alreadyImported: [String: AlreadyImportedMatch] = [:],
                               isFolder: Bool = false, recordIssue: ImportHistoryStore.ReadIssue? = nil, card: Card? = nil) -> ImportReview {
        let inputs = dates.enumerated().map { index, date in
            CullInput(path: "DSC\(index).ARW", captureDate: date, scores: PreviewScores(faceQuality: 0.5, aesthetics: 0.5, featurePrint: [1]))
        }
        let card = card ?? Card(volume: URL(fileURLWithPath: "/Volumes/Untitled"), name: "Untitled", rawCount: inputs.count)
        return ImportReview(card: card, frames: inputs, headers: [], settings: CullSettings(), isFolder: isFolder,
                            alreadyImported: alreadyImported, recordIssue: recordIssue)
    }

    private static func withMultiDayCopy(captures: [String], _ body: (RollModel, Card, URL) async throws -> Void) async throws {
        let saved = UserDefaults.standard.data(forKey: ImportSettings.key)
        defer { UserDefaults.standard.set(saved, forKey: ImportSettings.key) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-import-\(UUID().uuidString)")
        let volume = folder.appendingPathComponent("Untitled"), library = folder.appendingPathComponent("Library")
        let dcim = volume.appendingPathComponent("DCIM/100MSDCF")
        for directory in [dcim, library] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: folder) }
        for (offset, captured) in captures.enumerated() {
            let number = offset + 1
            try Data(previewARW(captured: captured, shade: Double(number) / Double(captures.count)))
                .write(to: dcim.appendingPathComponent(String(format: "DSC%05d.ARW", number)))
        }
        let model = RollModel(bookmarks: BookmarkStore(file: folder.appendingPathComponent("bookmarks.json"), securityScoped: false),
                              stocksDirectory: library, decisions: AutoDecisionStore(library: library), flagStore: FlagStore(library: library),
                              recipeLibrary: library, previewCache: folder.appendingPathComponent("Linear Previews"), digestsFile: nil,
                              presetStore: PresetStore(folder: folder.appendingPathComponent("Presets", isDirectory: true)))
        let card = Card(volume: volume, name: "Untitled", rawCount: captures.count)
        let parent = folder.appendingPathComponent("Imported", isDirectory: true)
        model.importSettings.destination = .folder(parent)
        model.keeperCopy = { try await KeeperCopy.run($0, to: $1, refusing: [], progress: $2) }
        model.offer(card, announce: false)
        try await body(model, card, parent)
        model.closeImport()
        await model.flagSave?.value
    }

    private static func withCard(frames: Int, _ body: (RollModel, Card) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-import-\(UUID().uuidString)")
        let volume = folder.appendingPathComponent("Untitled"), library = folder.appendingPathComponent("Library")
        let dcim = volume.appendingPathComponent("DCIM/100MSDCF")
        for directory in [dcim, library] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: folder) }
        for number in 1...frames {
            try Data(previewARW(captured: String(format: "2026:11:11 10:%02d:%02d", number / 60, number % 60),
                                shade: Double(number) / Double(frames)))
                .write(to: dcim.appendingPathComponent(String(format: "DSC%05d.ARW", number)))
        }
        let model = RollModel(bookmarks: BookmarkStore(file: folder.appendingPathComponent("bookmarks.json"), securityScoped: false),
                              stocksDirectory: library, decisions: AutoDecisionStore(library: library), flagStore: FlagStore(library: library),
                              recipeLibrary: library, previewCache: folder.appendingPathComponent("Linear Previews"), digestsFile: nil,
                              presetStore: PresetStore(folder: folder.appendingPathComponent("Presets", isDirectory: true)))
        let card = Card(volume: volume, name: "Untitled", rawCount: frames)
        model.offer(card, announce: false)
        try await body(model, card)
        model.closeImport()
        await model.flagSave?.value
    }

    private static func previewARW(captured: String, shade: Double) -> [UInt8] {
        let width = 160, height = 120
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(red: shade, green: 0.5, blue: 1 - shade, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let jpegData = NSMutableData()
        let destination = CGImageDestinationCreateWithData(jpegData, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        let jpeg = [UInt8](jpegData as Data)

        func u16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)] }
        func u32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8(v >> (8 * $0) & 0xFF) } }
        func entry(_ tag: Int, _ type: Int, _ count: Int, _ value: [UInt8]) -> [UInt8] {
            u16(tag) + u16(type) + u32(count) + value + [UInt8](repeating: 0, count: 4 - value.count)
        }
        let ifd0 = 8, exif = ifd0 + 2 + 3 * 12 + 4
        let date = Array(captured.utf8) + [0]
        let dateOffset = exif + 2 + 12 + 4
        let jpegOffset = dateOffset + date.count + date.count % 2
        return [0x49, 0x49] + u16(42) + u32(ifd0)
            + u16(3) + entry(0x0201, 4, 1, u32(jpegOffset)) + entry(0x0202, 4, 1, u32(jpeg.count)) + entry(0x8769, 4, 1, u32(exif)) + u32(0)
            + u16(1) + entry(0x9003, 2, date.count, u32(dateOffset)) + u32(0)
            + date + (date.count % 2 == 1 ? [0] : []) + jpeg
    }
}

private extension ImportSession {
    var review: ImportReview? {
        if case .reviewing(let review) = self { review } else { nil }
    }
}

import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import ArgentApp
@testable import ArgentRoll

@MainActor @Suite(.serialized) struct ImportRecordTests {
    @Test(arguments: [false, true])
    func anImportedThumbnailOnlyReferencesASavedPreview(writeFails: Bool) async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            if writeFails {
                try Data().write(to: URL(fileURLWithPath: model.coverStore.folder.path, isDirectory: false))
            }
            let context = try #require(CGContext(data: nil, width: 800, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                                                 space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.fill(CGRect(x: 0, y: 0, width: 800, height: 400))
            let image = try #require(context.makeImage())
            model.libraryCoverReader = { _ in .init(frameCount: 3, firstCapture: nil, covers: [image]) }
            let roll = try await fixture.importCard()
            let cover = try #require(model.rollCovers[roll.id]?.first)
            #expect(cover.thumbnail.width == 320)
            if writeFails {
                #expect(cover.source == nil)
                #expect(model.coverUpgradesNeeded.contains(roll.id))
                return
            }
            let source = try #require(cover.source)
            #expect(await model.coverStore.preview(for: source)?.width == 800)
        }
    }

    @Test func anUnreachableRollKeepsItsMatchesWithoutBeingAsked() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let roll = try await fixture.importCard()
            try FileManager.default.removeItem(atPath: roll.path)
            model.unavailableRolls.insert(roll.id)
            model.resolveImportRoll = { _ in Issue.record("The disconnected roll was asked for its folder"); return nil }

            let review = try await fixture.scan()
            #expect(review.alreadyImported.count == fixture.card.rawCount)
            #expect(review.alreadyImported.values.allSatisfy { $0.rollID == roll.id && $0.state == .notConnected })
        }
    }

    @Test(arguments: [false, true])
    func recordsFollowFramesIntoAnotherRollAfterTheOldRollIsForgotten(newRoll: Bool) async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let source = try await fixture.importCard()
            let frames = try await fixture.open(source)
            if newRoll {
                model.moveFrames(frames, toNewRollNamed: "Kyoto")
            } else {
                let target = try fixture.emptyRoll("Kyoto")
                model.moveFrames(frames, toRoll: target.id)
            }
            await model.frameMoveTask?.value
            let target = try #require(model.library.first { $0.name == "Kyoto" })
            #expect(RollScanner.rawFiles(in: URL(fileURLWithPath: target.path)).count == frames.count)
            model.removeLibraryRoll(id: source.id)
            model.unavailableRolls.insert(target.id)

            let review = try await fixture.scan()
            #expect(review.alreadyImported.count == frames.count)
            #expect(review.alreadyImported.values.allSatisfy { $0.rollID == target.id && $0.state == .notConnected })
            #expect(model.importHistory.records(in: source.id).isEmpty)
        }
    }

    @Test func aFrameTrashedAfterMovingIsMarkedRemovedInItsNewRoll() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let source = try await fixture.importCard(), target = try fixture.emptyRoll("Kyoto")
            model.moveFrames(try await fixture.open(source), toRoll: target.id)
            await model.frameMoveTask?.value
            let frames = try await fixture.open(target)
            try #require(frames.count == 3)
            model.removeFromRoll([frames[0]])
            await model.frameMoveTask?.value

            let review = try await fixture.scan()
            let removed = try #require(review.match(frames[0]))
            #expect(removed == AlreadyImportedMatch(rollID: target.id, rollName: "Kyoto", state: .removed))
            #expect(review.match(frames[1])?.state == .inRoll)
            #expect(model.importHistory.records(in: source.id).isEmpty)
        }
    }

    @Test func anUnrecordedArrivalForgetsTheDestinationsOldMark() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let target = try await fixture.importCard()
            let removed = try #require(try await fixture.open(target).first)
            model.removeFromRoll([removed])
            await model.frameMoveTask?.value
            let name = removed.url.lastPathComponent
            let marked = try #require(model.importHistory.records(in: target.id).first { $0.fingerprint.fileName == name.lowercased() })
            try #require(marked.removedAt != nil)

            let source = try fixture.emptyRoll("Kyoto")
            let raw = URL(fileURLWithPath: source.path).appendingPathComponent(name)
            try writeSequenceHeader(raw, captured: "2026:11:12 10:00:00", tail: Data("X".utf8))
            let incoming = try #require(try await fixture.open(source).first)
            try #require(model.importHistory.records(in: source.id).isEmpty)
            model.moveFrames([incoming], toRoll: target.id)
            await model.frameMoveTask?.value

            try #require(FileManager.default.fileExists(atPath: removed.url.path))
            #expect(model.importHistory.records(in: target.id).allSatisfy { $0.fingerprint.fileName != name.lowercased() })
            model.unavailableRolls.insert(target.id)
            let review = try await fixture.scan()
            #expect(review.match(removed) == nil)
        }
    }

    @Test func aTrashedFrameIsMarkedRemovedAndNamesItsRoll() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let roll = try await fixture.importCard()
            let frames = try await fixture.open(roll)
            model.removeFromRoll([frames[0]])
            await model.frameMoveTask?.value

            let review = try await fixture.scan()
            #expect(review.match(frames[0]) == AlreadyImportedMatch(rollID: roll.id, rollName: roll.name, state: .removed))
            #expect(review.match(frames[1])?.state == .inRoll)
        }
    }

    @Test func forgettingARollClearsItsPlainAndRemovedRecordsAndTheFramesAreNew() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let roll = try await fixture.importCard()
            let frames = try await fixture.open(roll)
            model.removeFromRoll([frames[0]])
            await model.frameMoveTask?.value
            model.removeLibraryRoll(id: roll.id)

            let review = try await fixture.scan()
            #expect(review.alreadyImported.isEmpty)
            #expect(review.importCount == frames.count)
            #expect(model.importHistory.records(in: roll.id).isEmpty)
        }
    }

    @Test func undoRemovingARollRestoresBothImportedAndRemovedFrameMatches() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let roll = try await fixture.importCard()
            let frames = try await fixture.open(roll)
            model.removeFromRoll([frames[0]])
            await model.frameMoveTask?.value
            let removal = try #require(model.removeLibraryRollWithUndo(id: roll.id))
            #expect(model.importHistory.records(in: roll.id).isEmpty)
            await model.restoreLibraryRoll(removal)?.value
            let review = try await fixture.scan()
            #expect(review.match(frames[0]) == AlreadyImportedMatch(rollID: roll.id, rollName: roll.name, state: .removed))
            #expect(review.match(frames[1]) == AlreadyImportedMatch(rollID: roll.id, rollName: roll.name, state: .inRoll))
        }
    }

    @Test func removalAndImmediateUndoDoNotWaitForAPendingHistoryWrite() async throws {
        let gate = WorkGate()
        try await Self.withCard(history: { file in
            ImportHistoryStore(file: file, saveDelay: .seconds(60)) { data, file in
                gate.hold()
                try data.write(to: file, options: .atomic)
            }
        }) { fixture in
            let model = fixture.model
            let roll = try fixture.emptyRoll("Kyoto")
            let first = ImportedFrameFingerprint(fileName: "A.ARW", byteSize: 10, captureDateMs: 100, cameraModel: "")
            let next = ImportedFrameFingerprint(fileName: "B.ARW", byteSize: 20, captureDateMs: 200, cameraModel: "")
            let history = model.importHistory
            history.record([.init(fingerprint: first, sha256: nil, rollID: roll.id)])
            let writing = Task.detached { history.flush() }
            defer { gate.release() }
            try await gate.waitUntilHeld()
            history.record([.init(fingerprint: next, sha256: nil, rollID: roll.id)])
            let removal = try #require(model.removeLibraryRollWithUndo(id: roll.id))
            #expect(model.library.isEmpty)
            await model.restoreLibraryRoll(removal)?.value
            #expect(model.library == [roll])
            gate.release()
            await writing.value
            #expect(Set(history.records(in: roll.id).map(\.fingerprint)) == [first, next])
        }
    }

    @Test func undoAfterLookupDoesNotResurrectAnImportRecordTheLookupDiscarded() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let roll = try await fixture.importCard()
            let folder = URL(fileURLWithPath: roll.path, isDirectory: true)
            let gone = try #require(RollScanner.rawFiles(in: folder).first)
            try FileManager.default.removeItem(at: gone)
            let gate = WorkGate()
            defer { gate.release() }
            model.resolveImportRoll = { _ in gate.hold(); return folder }
            model.startImport(fixture.card)
            try await gate.waitUntilHeld()
            let removal = try #require(model.removeLibraryRollWithUndo(id: roll.id))
            gate.release()
            await model.importTask?.value
            #expect(model.importHistory.records(in: roll.id).isEmpty)
            await model.restoreLibraryRoll(removal)?.value
            let restored = model.importHistory.records(in: roll.id)
            #expect(restored.count == 2)
            #expect(!restored.contains { $0.fingerprint.fileName == gone.lastPathComponent.lowercased() })
        }
    }

    @Test(arguments: [false, true])
    func aReplacementDuringLookupUsesItsOwnPreviewAndCullDate(originalHadPreview: Bool) async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let path = "DCIM/100MSDCF/DSC00001.ARW"
            let raw = fixture.card.volume.appendingPathComponent(path)
            if originalHadPreview {
                try Data(ImportSessionTests.previewARW(captured: "2026:11:11 10:00:00", shade: 0.5)).write(to: raw)
            }
            let roll = try await fixture.importCard()
            let gate = WorkGate()
            defer { gate.release() }
            let folder = URL(fileURLWithPath: roll.path, isDirectory: true)
            model.resolveImportRoll = { _ in gate.hold(); return folder }
            model.startImport(fixture.card)
            try await gate.waitUntilHeld()
            if originalHadPreview {
                try writeSequenceHeader(raw, captured: "2026:11:12 10:00:00", tail: Data("X".utf8))
            } else {
                try Data(ImportSessionTests.previewARW(captured: "2026:11:12 10:00:00", shade: 0.5))
                    .write(to: raw, options: .atomic)
            }
            let replacement = try #require(ImportedFrameFingerprint.read(from: raw))
            gate.release()
            await model.importTask?.value

            var review = try #require(model.currentImportReview)
            #expect(review.alreadyImported.count == 2)
            #expect(review.alreadyImported[path] == nil && review.isKept(path))
            #expect(review.defaultName == "2026-11-12")
            let frame = try #require(review.frames.first { $0.id == path }?.frame)
            #expect(frame.info.captureDate.map(ImportedFrameFingerprint.wholeMilliseconds) == replacement.captureDateMs)
            #expect(review.frames.last?.id == path)
            #expect((frame.info.preview == nil) == originalHadPreview)
            review.judge(with: .init(failedBelow: 2))
            #expect(review.verdicts[path]?.keep == originalHadPreview)
        }
    }

    @Test func repeatedReplacementsStopTheScanInsteadOfPublishingStaleScores() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let other = try fixture.emptyRoll("Other")
            let raw = fixture.card.volume.appendingPathComponent("DCIM/100MSDCF/DSC00001.ARW")
            let data = try Data(contentsOf: raw)
            let calls = Mutex(0)
            model.resolveImportRoll = { _ in
                let pass = calls.withLock { $0 += 1; return $0 }
                if pass <= 2 {
                    do { try data.write(to: raw, options: .atomic) }
                    catch { Issue.record(error) }
                }
                return URL(fileURLWithPath: other.path)
            }
            model.startImport(fixture.card)
            await model.importTask?.value
            #expect(calls.withLock { $0 } == 2)
            guard case .failed(_, let message, _) = model.importSession else {
                Issue.record("A changing file reached the review")
                return
            }
            #expect(message.contains(raw.lastPathComponent))
            #expect(model.importLookupFrameCount == nil)
        }
    }

    @Test func aRenameDuringLookupSuppliesTheCurrentRollName() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let roll = try await fixture.importCard()
            let gate = WorkGate()
            defer { gate.release() }
            model.resolveImportRoll = { _ in gate.hold(); return nil }
            model.startImport(fixture.card)
            try await gate.waitUntilHeld()
            model.renameLibraryRoll(id: roll.id, to: "Kyoto")
            gate.release()
            await model.importTask?.value

            let review = try #require(model.currentImportReview)
            #expect(review.alreadyImported.count == fixture.card.rawCount)
            #expect(review.alreadyImported.values.allSatisfy { $0.rollID == roll.id && $0.rollName == "Kyoto" })
        }
    }

    @Test func undoingRemovalDuringLookupKeepsTheRollInTheImportReview() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let roll = try await fixture.importCard()
            let gate = WorkGate()
            defer { gate.release() }
            model.resolveImportRoll = { _ in gate.hold(); return nil }
            model.startImport(fixture.card)
            try await gate.waitUntilHeld()
            let removal = try #require(model.removeLibraryRollWithUndo(id: roll.id))
            await model.restoreLibraryRoll(removal)?.value
            gate.release()
            await model.importTask?.value

            let review = try #require(model.currentImportReview)
            #expect(review.alreadyImported.count == fixture.card.rawCount)
            #expect(review.alreadyImported.values.allSatisfy { $0.rollID == roll.id })
            #expect(model.importHistory.records(in: roll.id).count == fixture.card.rawCount)
        }
    }

    @Test(arguments: [false, true])
    func reviewWaitsForUndoEvenWhenTheRollWasAbsentFromTheLookup(removedBeforeLookup: Bool) async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let roll = try await fixture.importCard()
            let other = try fixture.emptyRoll("Other")
            let first = removedBeforeLookup ? model.removeLibraryRollWithUndo(id: roll.id) : nil
            let lookup = WorkGate(), restoring = WorkGate()
            defer { lookup.release(); restoring.release() }
            let resolved = Mutex<[UUID: Int]>([:])
            let otherID = other.id, otherFolder = URL(fileURLWithPath: other.path, isDirectory: true)
            model.resolveImportRoll = { entry in
                resolved.withLock { $0[entry.id, default: 0] += 1 }
                lookup.hold()
                return entry.id == otherID ? otherFolder : nil
            }
            model.startImport(fixture.card)
            try await lookup.waitUntilHeld()
            let removal = try #require(first ?? model.removeLibraryRollWithUndo(id: roll.id))
            let resolve = model.bookmarks.folderPath
            model.bookmarks.folderPath = { roll in restoring.hold(); return resolve(roll) }
            let undo = try #require(model.restoreLibraryRoll(removal))
            try await restoring.waitUntilHeld()
            lookup.release()
            try await Task.sleep(for: .milliseconds(100))
            #expect(model.currentImportReview == nil)
            restoring.release()
            await undo.value
            await model.importTask?.value
            let review = try #require(model.currentImportReview)
            #expect(review.alreadyImported.count == fixture.card.rawCount)
            #expect(review.alreadyImported.values.allSatisfy { $0.rollID == roll.id })
            #expect(model.importHistory.records(in: roll.id).count == fixture.card.rawCount)
            #expect(resolved.withLock { $0 } == [roll.id: 1, other.id: 1])
        }
    }

    @Test(arguments: [false, true])
    func aRollThatDidNotAnswerIsAskedAgainWhenUndoRepeatsTheLookup(framesKept: Bool) async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let roll = try await fixture.importCard()
            let other = try fixture.emptyRoll("Other")
            let removal = try #require(model.removeLibraryRollWithUndo(id: other.id))
            if !framesKept {
                for raw in RollScanner.rawFiles(in: URL(fileURLWithPath: roll.path)) { try FileManager.default.removeItem(at: raw) }
            }
            let gate = WorkGate()
            defer { gate.release() }
            let rollID = roll.id, folder = model.resolveImportRoll
            let asked = Mutex(0)
            model.resolveImportRoll = { entry in
                guard entry.id == rollID, asked.withLock({ $0 += 1; return $0 }) == 1 else { return folder(entry) }
                gate.hold()
                return nil
            }
            model.startImport(fixture.card)
            try await gate.waitUntilHeld()
            await model.restoreLibraryRoll(removal)?.value
            gate.release()
            await model.importTask?.value

            let review = try #require(model.currentImportReview)
            #expect(asked.withLock { $0 } == 2)
            if framesKept {
                #expect(review.alreadyImported.count == fixture.card.rawCount)
                #expect(review.alreadyImported.values.allSatisfy { $0.rollID == rollID && $0.state == .inRoll })
            } else {
                #expect(review.alreadyImported.isEmpty)
            }
            #expect(model.importHistory.records(in: rollID).count == (framesKept ? fixture.card.rawCount : 0))
        }
    }

    @Test func forgettingARollDuringLookupWaitsToChangeTheRecord() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let roll = try await fixture.importCard()
            let gate = WorkGate()
            defer { gate.release() }
            model.resolveImportRoll = { _ in
                gate.hold()
                return nil
            }
            model.startImport(fixture.card)
            try await gate.waitUntilHeld()

            model.removeLibraryRoll(id: roll.id)
            #expect(model.library.isEmpty)
            #expect(model.importHistory.records(in: roll.id).count == 3)
            gate.release()
            await model.importTask?.value

            let review = try #require(model.currentImportReview)
            #expect(review.alreadyImported.isEmpty)
            #expect(model.importHistory.records(in: roll.id).isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func aStoppedCopyMakesARollWithOnlyTheFramesThatLanded(cardRemoved: Bool) async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let initial = try await fixture.scan()
            let unmovedCard = fixture.root.appendingPathComponent("Removed card")
            let card = fixture.card
            model.keeperCopy = { raws, folder, progress in
                _ = try await KeeperCopy.run([raws[1]], to: folder, allowsRawsVolume: true, progress: progress)
                _ = try await KeeperCopy.run([raws[0]], to: folder, allowsRawsVolume: true, progress: progress)
                try FileManager.default.removeItem(at: folder.appendingPathComponent(raws[0].lastPathComponent))
                if cardRemoved { try FileManager.default.moveItem(at: card.volume, to: unmovedCard) }
                throw CancellationError()
            }
            model.reviewImport { $0.name = "Market"; $0.selection = initial.frames[1].id }
            model.reviewImport { $0.setKept(false, for: [initial.frames[2].id]); $0.show(.toImport) }
            let before = try #require(model.currentImportReview)
            let kept = before.keepers[1]
            model.startCopy()
            await model.importTask?.value

            let roll = try #require(model.library.first)
            #expect(roll.origin == .imported && roll.source == card.name && roll.name == "Market" && roll.frameCount == 1)
            #expect(roll.firstCapture == kept.frame?.info.captureDate)
            #expect(model.rollCovers[roll.id] != nil)
            let folder = model.importFolder(for: before)
            let imported = ImportedFrames(count: 1, folder: folder)
            if cardRemoved {
                #expect(model.importSession == .failed(card: card, message: "Card Untitled was removed", imported: imported))
                try FileManager.default.moveItem(at: unmovedCard, to: card.volume)
            } else {
                var after = try #require(model.currentImportReview)
                #expect(after.stop?.imported == imported)
                after.stop = nil
                #expect(after == before)
            }
            #expect(RollScanner.rawFiles(in: folder).map(\.lastPathComponent) == [URL(fileURLWithPath: kept.id).lastPathComponent])
            model.closeImport()
            model.unavailableRolls.insert(roll.id)
            let review = try await fixture.scan()
            #expect(review.alreadyImported == [kept.id: AlreadyImportedMatch(rollID: roll.id, rollName: "Market", state: .notConnected)])
        }
    }

    @Test func aCompletedCopyRecordsItsVerifiedOutcomesOnlyWhenTheCopiesExist() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let review = try await fixture.scan()
            let folder = model.importFolder(for: review)
            model.keeperCopy = { raws, folder, progress in
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let existing = folder.appendingPathComponent(raws[0].lastPathComponent)
                try FileManager.default.copyItem(at: raws[0], to: existing)
                let outcomes = try await KeeperCopy.run(Array(raws.prefix(2)), to: folder, allowsRawsVolume: true, progress: progress)
                try FileManager.default.removeItem(at: folder.appendingPathComponent(raws[1].lastPathComponent))
                let conflicting = folder.appendingPathComponent(raws[2].lastPathComponent)
                try Data("Different contents".utf8).write(to: conflicting)
                return outcomes + [.conflict(existing: conflicting)]
            }
            model.startCopy()
            await model.importTask?.value

            let roll = try #require(model.library.first)
            let records = model.importHistory.records(in: roll.id)
            #expect(records.map(\.fingerprint.fileName) == [review.frames[0].frame?.url.lastPathComponent.lowercased()])
            #expect(records.first?.sha256 != nil)
            #expect(RollScanner.rawFiles(in: folder).count == 2)
        }
    }

    @Test func aVerifiedCopyWithoutAReadableHeaderIsRecordedButNeverMarksAnotherPhotoImported() async throws {
        try await Self.withCard { fixture in
            let raw = try #require(RollScanner.rawFiles(in: fixture.card.volume).first)
            let photo = try Data(contentsOf: raw)
            try Data(repeating: 0, count: photo.count).write(to: raw)
            let roll = try await fixture.importCard()
            let records = fixture.model.importHistory.records(in: roll.id)
            let landed = try #require(records.first { $0.fingerprint.fileName == raw.lastPathComponent.lowercased() })
            #expect(landed.sha256 != nil)
            #expect(landed.fingerprint.captureDateMs == nil)
            try photo.write(to: raw)
            let review = try await fixture.scan()
            let replacement = try #require(review.frames.first { $0.name == raw.deletingPathExtension().lastPathComponent })
            #expect(review.alreadyImported[replacement.id] == nil)
            #expect(review.alreadyImported.count + 1 == fixture.card.rawCount)
        }
    }

    @Test func aCompletedCopyWhoseFolderDisappearsInvalidatesTheExistingRollCount() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let review = try await fixture.scan()
            let folder = model.importFolder(for: review)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let roll = try #require(model.bookmarks.addRoll(folder, origin: .imported))
            model.bookmarks.updateRoll(id: roll.id) { $0.frameCount = 0 }
            model.library = model.bookmarks.rolls
            model.keeperCopy = { raws, folder, progress in
                let outcomes = try await KeeperCopy.run(raws, to: folder, allowsRawsVolume: true, progress: progress)
                try #require(outcomes.count == raws.count)
                for outcome in outcomes {
                    guard case .copied = outcome else { throw CocoaError(.fileWriteUnknown) }
                }
                try FileManager.default.removeItem(at: folder)
                return outcomes
            }

            model.startCopy()
            await model.importTask?.value

            let saved = try #require(model.bookmarks.roll(id: roll.id))
            let shown = try #require(model.library.first { $0.id == roll.id })
            #expect(saved.frameCount == nil)
            #expect(shown.frameCount == nil)
            #expect(model.importHistory.records(in: roll.id).isEmpty)
        }
    }

    @Test func closingTheLookupCannotOpenAReview() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let roll = try await fixture.importCard()
            let frames = try await fixture.open(roll)
            let gate = WorkGate()
            defer { gate.release() }
            let wasCancelled = Mutex(false)
            model.resolveImportRoll = { _ in
                gate.hold()
                wasCancelled.withLock { $0 = Task.isCancelled }
                return nil
            }
            model.startImport(fixture.card)
            let task = try #require(model.importTask)
            try await gate.waitUntilHeld()

            model.closeImport()
            #expect(model.importSession == .idle)
            #expect(!model.canChangeFrames(frames))
            gate.release()
            await task.value
            #expect(wasCancelled.withLock { $0 })
            #expect(model.importSession == .idle)
            #expect(model.importLookupFrameCount == nil)
            #expect(model.canChangeFrames(frames))
        }
    }

    @Test func theWaitNamesTheLookupAndCountsItsFrames() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            _ = try fixture.emptyRoll("Kyoto")
            let gate = WorkGate()
            defer { gate.release() }
            model.resolveImportRoll = { _ in gate.hold(); return nil }
            model.startImport(fixture.card)
            try await gate.waitUntilHeld()

            guard case .scanning(_, let done, let total) = model.importSession else {
                Issue.record("Expected to see the wait while the lookup was held")
                return
            }
            let wait = ImportTopBar.scanningWait(done, of: total, lookupFrameCount: model.importLookupFrameCount)
            #expect(wait.title == "Finding frames already in a roll…")
            #expect(wait.detail == "3 frames")
            #expect(ImportTopBar.subtitle(model.importSession, lookupFrameCount: model.importLookupFrameCount) == wait.title)
            gate.release()
            await model.importTask?.value
            #expect(model.currentImportReview != nil)
        }
    }

    @Test func theTrashSeesTheSavedMarkAndARefusedFrameKeepsItsPlainRecord() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let roll = try await fixture.importCard()
            await fixture.flushRecord()
            let frames = try await fixture.open(roll)
            let recordFile = fixture.recordFile
            model.trashFrames = { urls in
                let disk = ImportHistoryStore(file: recordFile).records(in: roll.id)
                let marked = disk.filter { $0.removedAt != nil }.map(\.fingerprint.fileName)
                #expect(marked == urls.map { $0.lastPathComponent.lowercased() })
                #expect(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
                return urls.map { _ in .failed("The Trash refused the frame") }
            }
            model.removeFromRoll([frames[0]])
            await model.frameMoveTask?.value

            let records = model.importHistory.records(in: roll.id)
            #expect(records.count == frames.count)
            #expect(records.allSatisfy { $0.removedAt == nil })
            #expect(FileManager.default.fileExists(atPath: frames[0].url.path))
        }
    }

    @Test func theTrashRefusingADifferentFrameWithTheSameNamePreservesTheOldMark() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let roll = try await fixture.importCard()
            let (frame, old) = try await fixture.replaceTrashedFrame(in: roll)
            model.trashFrames = { urls in urls.map { _ in .failed("The Trash refused the frame") } }

            model.removeFromRoll([frame])
            let removal = try #require(model.frameMoveTask)
            await removal.value

            #expect(FileManager.default.fileExists(atPath: frame.url.path))
            #expect(model.importHistory.records(in: roll.id).first { $0.fingerprint == old.fingerprint } == old)
        }
    }

    @Test func aMoveSeesTheSavedRemovalAndKeepsAFrameWhoseNameIsTaken() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let source = try await fixture.importCard(), target = try fixture.emptyRoll("Kyoto")
            await fixture.flushRecord()
            let frames = try await fixture.open(source)
            let to = URL(fileURLWithPath: target.path, isDirectory: true)
            try Data("Name taken".utf8).write(to: to.appendingPathComponent(frames[0].url.lastPathComponent))
            let recordFile = fixture.recordFile
            model.moveFrameFiles = { urls, folder in
                let disk = ImportHistoryStore(file: recordFile).records(in: source.id)
                #expect(disk.count == 1)
                #expect(disk.allSatisfy { record in !urls.contains { $0.lastPathComponent.lowercased() == record.fingerprint.fileName } })
                return FrameFiles.move(urls, into: folder)
            }
            model.moveFrames(Array(frames.prefix(2)), toRoll: target.id)
            await model.frameMoveTask?.value
            model.unavailableRolls.insert(source.id)
            model.unavailableRolls.insert(target.id)

            let review = try await fixture.scan()
            #expect(review.match(frames[0]) == AlreadyImportedMatch(rollID: source.id, rollName: source.name, state: .notConnected))
            #expect(review.match(frames[1]) == AlreadyImportedMatch(rollID: target.id, rollName: target.name, state: .notConnected))
        }
    }

    @Test func bothRollsHaveTheirFrameCountsBeforeAnyCoverReread() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let source = try await fixture.importCard(), target = try fixture.emptyRoll("Kyoto")
            let frames = try await fixture.open(source)
            let targetFolder = URL(fileURLWithPath: target.path, isDirectory: true)
            try FileManager.default.copyItem(at: frames[2].url, to: targetFolder.appendingPathComponent("OTHER.ARW"))
            model.bookmarks.updateRoll(id: target.id) { $0.frameCount = 1 }
            model.libraryCoverReader = { _ in nil }

            model.moveFrames(Array(frames.prefix(2)), toRoll: target.id)
            await model.frameMoveTask?.value
            #expect(model.library.first { $0.id == source.id }?.frameCount == 1)
            #expect(model.library.first { $0.id == target.id }?.frameCount == 3)
        }
    }

    @Test(arguments: [false, true])
    func aMoveDropsOldRemovedRecordsForFramesWithTheSameName(nameTaken: Bool) async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let source = try await fixture.importCard()
            let (frame, old) = try await fixture.replaceTrashedFrame(in: source)
            let target = try fixture.emptyRoll("Kyoto")
            let destination = URL(fileURLWithPath: target.path).appendingPathComponent(frame.url.lastPathComponent)
            if nameTaken { try FileManager.default.copyItem(at: frame.url, to: destination) }

            model.moveFrames([frame], toRoll: target.id)
            await model.frameMoveTask?.value

            #expect(FileManager.default.fileExists(atPath: frame.url.path) == nameTaken)
            #expect(FileManager.default.fileExists(atPath: destination.path))
            for roll in [source, target] {
                #expect(model.importHistory.records(in: roll.id).allSatisfy { $0.fingerprint.fileName != old.fingerprint.fileName })
            }
        }
    }

    @Test(arguments: [false, true])
    func readingAndReviewingAnImportRefuseBothWaysAFrameCanLeave(reviewing: Bool) async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let roll = try await fixture.importCard(), target = try fixture.emptyRoll("Kyoto")
            let frames = try await fixture.open(roll)
            #expect(model.canChangeFrames(frames))
            model.askAboutRemovingFrames = { _ in Issue.record("Remove from Roll was offered during import"); return false }

            model.startImport(fixture.card)
            if reviewing {
                await model.importTask?.value
                try #require(model.currentImportReview != nil)
            }
            #expect(model.changeFramesHelp == "Frames can leave the roll when the import is done")
            #expect(!model.canChangeFrames(frames))
            model.removeFromRoll(frames)
            model.moveFrames(frames, toRoll: target.id)
            let move = model.frameMoveTask
            #expect(move == nil)
            await move?.value
            #expect(frames.allSatisfy { FileManager.default.fileExists(atPath: $0.url.path) })
            model.closeImport()
            await model.importTask?.value
        }
    }

    @Test func theLookupUsesTheRecordsAndRollsAfterAFrameFinishesMoving() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let source = try await fixture.importCard(), target = try fixture.emptyRoll("Kyoto")
            let frames = try await fixture.open(source)
            let gate = WorkGate()
            defer { gate.release() }
            model.moveFrameFiles = { urls, folder in gate.hold(); return FrameFiles.move(urls, into: folder) }
            model.moveFrames([frames[0]], toRoll: target.id)
            try await gate.waitUntilHeld()
            model.unavailableRolls.formUnion([source.id, target.id])
            model.startImport(fixture.card)
            try await Self.waitUntil {
                if case .scanning(_, let done, let total) = model.importSession { return done == total }
                return true
            }
            try await Task.sleep(for: .milliseconds(100))
            #expect(model.currentImportReview == nil)
            gate.release()
            await model.frameMoveTask?.value
            await model.importTask?.value

            let review = try #require(model.currentImportReview)
            #expect(review.match(frames[0])?.rollID == target.id)
        }
    }

    @Test func forgettingRollsInFlightDoesNotRestoreTheirRecords() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let source = try await fixture.importCard(), target = try fixture.emptyRoll("Kyoto")
            let frames = try await fixture.open(source)
            let gate = WorkGate()
            defer { gate.release() }
            model.moveFrameFiles = { urls, folder in gate.hold(); return FrameFiles.move(urls, into: folder) }
            let targetFolder = URL(fileURLWithPath: target.path, isDirectory: true)
            try Data("Name taken".utf8).write(to: targetFolder.appendingPathComponent(frames[0].url.lastPathComponent))

            model.moveFrames(frames, toRoll: target.id)
            try await gate.waitUntilHeld()
            model.removeLibraryRoll(id: source.id)
            model.removeLibraryRoll(id: target.id)
            gate.release()
            await model.frameMoveTask?.value

            #expect(model.library.isEmpty)
            #expect(model.importHistory.records(in: source.id).isEmpty)
            #expect(model.importHistory.records(in: target.id).isEmpty)
        }
    }

    @Test func aRollForgottenDuringRecordingStaysForgotten() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let roll = try await fixture.importCard()
            let frames = try await fixture.open(roll)
            let review = try await fixture.scan()
            model.reviewImport { $0.setKept(true, for: review.frames.map(\.id)) }
            let gate = WorkGate()
            defer { gate.release() }
            model.libraryCoverReader = { folder in gate.hold(); return RollCoverStore.read(folder) }
            model.startCopy()
            try await gate.waitUntilHeld()

            #expect(!model.canChangeFrames(frames))
            #expect(model.changeFramesHelp == "Frames can leave the roll when the import is done")
            model.removeLibraryRoll(id: roll.id)
            gate.release()
            await model.importTask?.value

            #expect(model.library.isEmpty)
            #expect(model.importHistory.count == 0)
        }
    }

    @Test func recordingWaitsForAnExistingMoveAndBlocksAnotherMove() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let source = try await fixture.importCard(), target = try fixture.emptyRoll("Kyoto")
            let frames = try await fixture.open(source)
            let review = try await fixture.scan()
            model.reviewImport {
                $0.name = "Market"
                $0.setKept(true, for: review.frames.map(\.id))
            }
            let gate = WorkGate()
            defer { gate.release() }
            model.moveFrameFiles = { urls, folder in
                gate.hold()
                return FrameFiles.move(urls, into: folder)
            }
            let readMarket = Mutex(false)
            model.libraryCoverReader = { folder in
                if folder.lastPathComponent == "Market" { readMarket.withLock { $0 = true } }
                return RollCoverStore.read(folder)
            }
            model.startCopy()
            model.moveFrames([frames[0]], toRoll: target.id)
            try await gate.waitUntilHeld()
            try await Self.waitUntil { model.isRecordingImport || model.importSession == .idle }
            #expect(model.isRecordingImport)
            #expect(!model.canChangeFrames(frames))
            #expect(model.changeFramesHelp == "Frames can leave the roll when the import is done")
            try await Task.sleep(for: .milliseconds(100))
            #expect(!readMarket.withLock { $0 })
            gate.release()
            await model.frameMoveTask?.value
            await model.importTask?.value

            let market = try #require(model.library.first { $0.name == "Market" })
            #expect(model.importHistory.records(in: market.id).count == 3)
            #expect(model.importHistory.records(in: target.id).count == 1)
        }
    }

    @Test func quitWaitsForAStoppedCopyToRecordAndFlushItsLandedFrame() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            _ = try await fixture.scan()
            let (copied, report) = AsyncStream<Void>.makeStream()
            let (wait, endWait) = AsyncStream<Void>.makeStream()
            defer { endWait.finish() }
            model.keeperCopy = { raws, folder, progress in
                defer { report.finish() }
                return try await KeeperCopy.run([raws[0]], to: folder, allowsRawsVolume: true) { raw, outcome in
                    await progress(raw, outcome)
                    report.finish()
                    for await _ in wait {}
                }
            }
            model.startCopy()
            for await _ in copied {}
            model.isQuitting = true
            await model.finishWritesForQuit()

            let roll = try #require(model.library.first)
            let saved = ImportHistoryStore(file: fixture.recordFile).records(in: roll.id)
            #expect(saved.count == 1)
            #expect(saved.first?.fingerprint.fileName == "dsc00001.arw")
        }
    }

    @Test(arguments: [false, true])
    func quitWaitsForUndoToRestoreBothTheBookmarkAndTheSavedHistory(duringLookup: Bool) async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let roll = try await fixture.importCard()
            _ = try fixture.emptyRoll("Other")
            let lookup = WorkGate(), restoring = WorkGate()
            defer { lookup.release(); restoring.release() }
            if duringLookup {
                model.resolveImportRoll = { _ in lookup.hold(); return nil }
                model.startImport(fixture.card)
                try await lookup.waitUntilHeld()
            }
            let removal = try #require(model.removeLibraryRollWithUndo(id: roll.id))
            let resolve = model.bookmarks.folderPath
            model.bookmarks.folderPath = { roll in restoring.hold(); return resolve(roll) }
            let undo = try #require(model.restoreLibraryRoll(removal))
            model.isQuitting = true
            let release = Task {
                try await restoring.waitUntilHeld()
                lookup.release()
                try? await Task.sleep(for: .milliseconds(100))
                restoring.release()
            }
            await model.finishWritesForQuit()
            let library = BookmarkStore(file: model.bookmarks.file, securityScoped: false)
            let saved = ImportHistoryStore(file: fixture.recordFile).records(in: roll.id)
            #expect(library.roll(id: roll.id) == roll)
            #expect(saved.count == fixture.card.rawCount)
            try await release.value
            await undo.value
        }
    }

    @Test func quitWaitsForMovedRecordsToBeSavedUnderTheirNewRoll() async throws {
        try await Self.withCard { fixture in
            let model = fixture.model
            let source = try await fixture.importCard(), target = try fixture.emptyRoll("Kyoto")
            let frames = try await fixture.open(source)
            let gate = WorkGate()
            defer { gate.release() }
            model.moveFrameFiles = { urls, folder in
                gate.hold()
                return FrameFiles.move(urls, into: folder)
            }
            model.moveFrames([frames[0]], toRoll: target.id)
            try await gate.waitUntilHeld()
            model.isQuitting = true
            let quit = Task { await model.finishWritesForQuit() }
            let release = Task {
                try? await Task.sleep(for: .milliseconds(100))
                gate.release()
            }
            await quit.value

            let saved = ImportHistoryStore(file: fixture.recordFile).records(in: target.id)
            #expect(saved.map(\.fingerprint.fileName) == [frames[0].url.lastPathComponent.lowercased()])
            await release.value
        }
    }

    @Test func aDamagedRecordIsReportedInTheReview() async throws {
        try await Self.withCard(prepareRecord: { file, _ in try Data("damaged".utf8).write(to: file) }) { fixture in
            let review = try await fixture.scan()
            #expect(review.recordIssue == .damaged)
        }
    }

    @Test func aLaterRecordVersionIsReportedInTheReview() async throws {
        try await Self.withCard(prepareRecord: { file, raw in
            let store = ImportHistoryStore(file: file)
            let fingerprint = try #require(ImportedFrameFingerprint.read(from: raw))
            store.record([.init(fingerprint: fingerprint, sha256: nil, rollID: UUID())])
            store.flush()
            let data = try Data(contentsOf: file)
            var document = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            document["version"] = 999
            try JSONSerialization.data(withJSONObject: document).write(to: file)
        }) { fixture in
            let review = try await fixture.scan()
            #expect(review.recordIssue == .laterVersion)
        }
    }

    @Test func aReachableRollWithItsCopyMissingNoLongerMatches() async throws {
        try await Self.withCard { fixture in
            let roll = try await fixture.importCard()
            let folder = URL(fileURLWithPath: roll.path, isDirectory: true)
            try FileManager.default.removeItem(at: folder.appendingPathComponent("DSC00001.ARW"))

            let review = try await fixture.scan()
            #expect(review.alreadyImported.count == 2)
            #expect(review.alreadyImported.values.allSatisfy { $0.state == .inRoll })
            #expect(fixture.model.importHistory.records(in: roll.id).count == 2)
        }
    }

    private static func withCard(prepareRecord: (URL, URL) throws -> Void = { _, _ in },
                                 history: (URL) -> ImportHistoryStore = { ImportHistoryStore(file: $0) },
                                 _ body: (Fixture) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("argent-import-record-\(UUID().uuidString)")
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
        let recordFile = root.appendingPathComponent("ImportHistory.json")
        try prepareRecord(recordFile, raws[0])
        let model = RollModel(bookmarks: BookmarkStore(file: root.appendingPathComponent("bookmarks.json"), securityScoped: false),
                              importHistory: history(recordFile), stocksDirectory: rolls,
                              decisions: AutoDecisionStore(library: rolls), flagStore: FlagStore(library: rolls),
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
            try await body(Fixture(model: model, card: card, root: root, recordFile: recordFile))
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
        let recordFile: URL

        func scan() async throws -> ImportReview {
            model.startImport(card)
            await model.importTask?.value
            return try #require(model.currentImportReview)
        }

        func importCard() async throws -> BookmarkStore.LibraryRoll {
            _ = try await scan()
            model.startCopy()
            await model.importTask?.value
            return try #require(model.library.first)
        }

        func flushRecord() async {
            let history = model.importHistory
            await Task.detached { history.flush() }.value
        }

        func open(_ roll: BookmarkStore.LibraryRoll) async throws -> [Frame] {
            await model.open(URL(fileURLWithPath: roll.path, isDirectory: true))
            await model.manualRestoreTask?.value
            return try #require(model.roll?.frames)
        }

        func replaceTrashedFrame(in roll: BookmarkStore.LibraryRoll) async throws -> (Frame, ImportHistoryStore.Record) {
            let original = try #require(try await open(roll).first)
            model.removeFromRoll([original])
            let removal = try #require(model.frameMoveTask)
            await removal.value
            let name = original.url.lastPathComponent.lowercased()
            let old = try #require(model.importHistory.records(in: roll.id).first { $0.fingerprint.fileName == name })
            try #require(old.removedAt != nil)
            try writeSequenceHeader(original.url, captured: "2026:11:12 10:00:00", tail: Data("X".utf8))
            let replacement = try #require(ImportedFrameFingerprint.read(from: original.url))
            try #require(replacement.byteSize == old.fingerprint.byteSize && !replacement.matches(old.fingerprint))
            let frame = try #require(try await open(roll).first { $0.url == original.url })
            return (frame, old)
        }

        func emptyRoll(_ name: String) throws -> BookmarkStore.LibraryRoll {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let roll = try #require(model.bookmarks.addRoll(folder, origin: .inPlace))
            model.library = model.bookmarks.rolls
            return roll
        }
    }

    private static func waitUntil(_ ready: () -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(5)
        while !ready(), ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(1)) }
        try #require(ready(), "Expected background work to reach the gate")
    }

    private final class WorkGate: Sendable {
        private let held = Mutex(false)
        private let proceed = DispatchSemaphore(value: 0)

        func hold() {
            let first = held.withLock { held in
                let first = !held
                held = true
                return first
            }
            guard first else { return }
            if proceed.wait(timeout: .now() + 15) == .timedOut { Issue.record("The gate was never released") }
        }

        func release() { proceed.signal() }

        @MainActor func waitUntilHeld() async throws {
            try await ImportRecordTests.waitUntil { held.withLock { $0 } }
        }
    }
}

private extension RollModel {
    var currentImportReview: ImportReview? {
        if case .reviewing(let review) = importSession { review } else { nil }
    }
}

private extension ImportReview {
    func match(_ frame: Frame) -> AlreadyImportedMatch? {
        frames.first { $0.name == frame.name }.flatMap { alreadyImported[$0.id] }
    }
}

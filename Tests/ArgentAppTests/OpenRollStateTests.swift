import AppKit
@testable import ArgentRoll
import Foundation
import Testing
@testable import ArgentApp

@MainActor @Suite(.serialized) struct OpenRollStateTests {
    private static func withModel(raws: Int = 2, junk: Int = 0,
                                  _ body: (RollModel, _ roll: URL, _ other: URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-open-roll-\(UUID().uuidString)")
        let roll = folder.appendingPathComponent("Roll"), other = folder.appendingPathComponent("Other")
        let library = folder.appendingPathComponent("Library")
        for directory in [roll, other, library] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: folder) }
        for index in 0..<raws { try writeHeader(roll.appendingPathComponent("DSC\(index + 1).ARW")) }
        for index in 0..<junk { try Data("not a raw \(index)".utf8).write(to: roll.appendingPathComponent("BAD\(index + 1).ARW")) }
        try writeHeader(other.appendingPathComponent("DSC1.ARW"))
        let model = RollModel(bookmarks: BookmarkStore(file: folder.appendingPathComponent("bookmarks.json"), securityScoped: false),
                              stocksDirectory: library, decisions: AutoDecisionStore(library: library), flagStore: FlagStore(library: library),
                              recipeLibrary: library, previewCache: folder.appendingPathComponent("Linear Previews"), digestsFile: nil,
                              presetStore: PresetStore(folder: folder.appendingPathComponent("Presets", isDirectory: true)))
        try await body(model, roll, other)
        await model.flagSave?.value
    }

    private static func writeHeader(_ url: URL) throws {
        func u16(_ value: Int) -> [UInt8] { [UInt8(value & 255), UInt8(value >> 8 & 255)] }
        func u32(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(value >> (8 * $0) & 255) } }
        let exif = 8 + 2 + 12 + 4
        var bytes = [UInt8]([0x49, 0x49]) + u16(42) + u32(8)
        bytes += u16(1) + u16(0x8769) + u16(4) + u32(1) + u32(exif) + u32(0)
        bytes += u16(1) + u16(0x8827) + u16(3) + u32(1) + u16(100) + u16(0) + u32(0)
        try (Data(bytes) + Data(UUID().uuidString.utf8)).write(to: url, options: .atomic)
    }

    @Test func openedRollsJoinTheLibraryAndTheOneOpenNowIsMarked() async throws {
        try await Self.withModel { model, roll, other in
            #expect(model.library.isEmpty && model.openLibraryRoll == nil)
            await model.open(other)
            await model.open(roll)
            #expect(model.recents.map(\.name) == ["Roll", "Other"])
            #expect(Set(model.library.map(\.name)) == ["Roll", "Other"])
            #expect(model.library.allSatisfy { $0.origin == .inPlace && $0.opened != nil })
            #expect(model.library.first { $0.name == "Roll" }?.frameCount == 2)
            #expect(model.libraryFrameCount == 3)
            #expect(model.openLibraryRoll?.name == "Roll")
            let id = try #require(model.openLibraryRoll?.id)
            await model.open(roll)
            #expect(model.library.count == 2 && model.openLibraryRoll?.id == id)
            #expect(Set(BookmarkStore(file: model.bookmarks.file, securityScoped: false).rolls.map(\.name)) == ["Roll", "Other"])

            model.showWorkspacePage(.rolls)
            #expect(model.workspacePage == .rolls)
            model.openLibraryRoll(id: id)
            #expect(model.workspacePage == .roll)
            #expect(model.roll?.folder.canonicalPath == roll.canonicalPath)
        }
    }

    @Test func theFilterFindsRollsByNameAndTheOrderIsByDate() async throws {
        try await Self.withModel { model, roll, other in
            await model.open(other)
            await model.open(roll)
            let rollID = try #require(model.library.first { $0.name == "Roll" }?.id)
            let otherID = try #require(model.library.first { $0.name == "Other" }?.id)
            model.bookmarks.updateRoll(id: rollID) { $0.firstCapture = Date(timeIntervalSince1970: 2_000_000_000) }
            model.bookmarks.updateRoll(id: otherID) { $0.firstCapture = Date(timeIntervalSince1970: 1_000_000_000) }
            model.library = model.bookmarks.rolls
            #expect(model.libraryRolls().map(\.name) == ["Roll", "Other"])
            #expect(model.libraryRolls(oldestFirst: true).map(\.name) == ["Other", "Roll"])
            #expect(model.libraryRolls(matching: "oth").map(\.name) == ["Other"])
            #expect(model.libraryRolls(matching: "  ").count == 2)
            #expect(model.libraryRolls(matching: "nothing").isEmpty)
            let sections = RollMonth.grouping(model.libraryRolls())
            #expect(sections.map(\.id) == ["2033-5", "2001-9"])
            let style = Date.FormatStyle(calendar: Calendar(identifier: .gregorian), timeZone: .gmt).month(.wide).year()
            #expect(sections.map(\.title) == model.libraryRolls().map { $0.date.formatted(style) })
        }
    }

    @Test func theBrowserSearchesDatesAndSourcesWithoutChangingNamesOrMonthFolds() async throws {
        try await Self.withModel { model, roll, other in
            let original = try #require(model.bookmarks.addRoll(roll, name: "2026-12-08", origin: .imported, source: "Montréal"))
            let capture = try Date("2026-12-08T00:20:00Z", strategy: .iso8601)
            let entry = try #require(model.bookmarks.updateRoll(id: original.id) {
                $0.firstCapture = capture
                $0.frameCount = 14
                $0.shownFrameCount = 11
            })
            let earlier = try #require(model.bookmarks.addRoll(other, name: "Weekend", origin: .inPlace,
                                                              at: capture.addingTimeInterval(-30 * 86400)))
            model.library = model.bookmarks.rolls
            let style = Date.FormatStyle(calendar: Calendar(identifier: .gregorian), timeZone: .gmt)
            let day = capture.formatted(style.month(.wide).day())
            let abbreviated = capture.formatted(style.weekday(.abbreviated).month(.abbreviated).day())
            let month = capture.formatted(style.month(.wide).year())
            #expect(entry.displayName == day && entry.dateStamp == capture.formatted(style.weekday(.wide)))
            #expect(entry.name == "2026-12-08")
            let browser = RollsBrowser()
            let december = try #require(browser.results(in: model).months.first)
            #expect(december.title == month)
            browser.toggle(december)
            for query in ["  MONTREAL ", abbreviated, month, "2026-12-08", day, entry.dateStamp] {
                browser.query = query
                let matches = browser.results(in: model)
                #expect(matches.months == [december])
                #expect(matches.frames == 11 && matches.count == 1)
                #expect(!browser.isCollapsed(december))
                browser.toggle(december)
            }
            browser.query = ""
            browser.oldestFirst = true
            #expect(browser.isCollapsed(december))
            #expect(browser.results(in: model).months.flatMap(\.rolls) == [earlier, entry])
            #expect(RollsBrowser().results(in: model).months.first == december)
        }
    }

    @Test func repeatedSearchTracksChangesToTheSameRollAndItsDateFormat() async throws {
        try await Self.withModel { model, roll, _ in
            let nearMidnight = try Date("2026-12-08T00:20:00Z", strategy: .iso8601)
            var entry = try #require(model.bookmarks.addRoll(roll, name: "Winter", origin: .imported,
                                                             source: "Montréal", at: nearMidnight))
            var index = await RollSearchIndex.prepared(for: [entry])
            func finds(_ query: String, locale: String = "en_US", zone: TimeZone = .gmt) -> Bool {
                index.filter([entry], matching: query, locale: Locale(identifier: locale), localTimeZone: zone) == [entry]
            }
            let malayalam = Locale(identifier: "ml_IN")
            let weekday = nearMidnight.formatted(Date.FormatStyle(locale: malayalam, timeZone: .gmt).weekday(.wide))
            #expect(finds(weekday, locale: malayalam.identifier))
            #expect(finds("8 December", locale: "en_GB"))
            #expect(!finds("December 8", locale: "en_GB"))
            #expect(finds("8 décembre", locale: "fr_FR"))
            #expect(!finds("December", locale: "fr_FR"))
            #expect(finds("Tue, Dec 8"))
            #expect(finds("montreal"))
            #expect(finds("WINTER"))
            entry.name = "Market"
            #expect(!finds("Winter"))
            #expect(finds("Market"))
            entry.source = "Québec"
            #expect(!finds("montreal"))
            #expect(finds("quebec"))
            let denver = try #require(TimeZone(identifier: "America/Denver"))
            #expect(finds("2026-12-07", zone: denver))
            #expect(!finds("2026-12-08", zone: denver))
            entry.firstCapture = nearMidnight
            #expect(finds("2026-12-08", zone: denver))
            entry.firstCapture = nearMidnight.addingTimeInterval(86400)
            #expect(!finds("2026-12-08", zone: denver))
            #expect(finds("2026-12-09", zone: denver))
        }
    }

    @Test func switchingLayoutsAnchorsTheFirstVisibleRollUntilTheUserChangesTheResults() async throws {
        try await Self.withModel { model, roll, other in
            let settings = AppearanceSettings(defaults: ScratchDefaults(), systemIsDark: true)
            let earlier = try #require(model.bookmarks.addRoll(other, origin: .inPlace, at: Date(timeIntervalSince1970: 10)))
            let later = try #require(model.bookmarks.addRoll(roll, origin: .inPlace, at: Date(timeIntervalSince1970: 20)))
            model.library = model.bookmarks.rolls
            let browser = RollsBrowser()
            browser.visible = [earlier.id, later.id]
            browser.offset = 340
            browser.switchLayout(to: .covers, settings: settings, model: model)
            #expect(browser.layoutPosition == .roll(later.id, returnTo: 340))
            browser.switchLayout(to: .filmstrips, settings: settings, model: model)
            #expect(browser.layoutPosition == .offset(340))
            browser.oldestFirst = true
            #expect(browser.layoutPosition == nil && browser.offset == 0)
            browser.offset = 184
            browser.switchLayout(to: .covers, settings: settings, model: model)
            #expect(browser.layoutPosition == .roll(earlier.id, returnTo: 184))
            browser.query = earlier.name
            #expect(browser.layoutPosition == nil && browser.offset == 0)
        }
    }

    @Test func aRollsMenuOpensShowsRenamesAndRemoves() async throws {
        try await Self.withModel { model, roll, other in
            await model.open(other)
            await model.open(roll)
            let entry = try #require(model.library.first { $0.name == "Other" })
            let browser = RollsBrowser()
            let present: (RollPresentation) -> Void = { browser.presentation = $0 }
            var entries = LibraryRollMenu.entries(for: entry, model: model, present: present)
            #expect(entries.titles == ["Open", "Quick Look", "—", "Roll Info", "Show in Finder", "Rename…", "—", "Remove from Rolls…"])
            #expect(entries.map(\.id) == ["roll.open", "roll.preview", "divider.2", "roll.info", "roll.showInFinder", "roll.rename",
                                         "divider.6", "roll.remove"])
            #expect(entries.allSatisfy { $0.isDivider || $0.id == "roll.preview" || $0.isEnabled })
            #expect(entries.entry("roll.preview")?.isEnabled == false)
            entries.entry("roll.info")?.choose()
            #expect(browser.presentation == .info(entry.id))
            browser.presentation = nil
            let open = try #require(model.openLibraryRoll)
            #expect(LibraryRollMenu.entries(for: open, model: model, present: present).entry("roll.open")?.title == "Back to Roll")

            entries.entry("roll.open")?.choose()
            for _ in 0..<500 where model.roll?.folder.canonicalPath != other.canonicalPath || model.isScanning {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(model.roll?.folder.canonicalPath == other.canonicalPath)

            entries.entry("roll.rename")?.choose()
            #expect(model.renamingRoll == entry.id)
            model.renameLibraryRoll(id: entry.id, to: "  Saturday market ")
            #expect(model.renamingRoll == nil && model.library.first { $0.id == entry.id }?.name == "Saturday market")
            model.renameLibraryRoll(id: entry.id, to: " ")
            #expect(model.library.first { $0.id == entry.id }?.name == "Saturday market")
            #expect(FileManager.default.fileExists(atPath: other.path))

            let gone = try #require(model.library.first { $0.name == "Roll" })
            try FileManager.default.removeItem(at: roll)
            model.showLibraryRollInFinder(id: gone.id)
            #expect(model.unavailableRolls == [gone.id] && model.message == "Roll is not available")
            let bitmap = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                                 space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            model.rollCovers[gone.id] = [.init(thumbnail: try #require(bitmap.makeImage()))]
            entries = LibraryRollMenu.entries(for: gone, model: model, present: present)
            #expect(entries.entry("roll.showInFinder")?.isEnabled == false)
            #expect(entries.entry("roll.open")?.title == "Check Connection")
            entries.entry("roll.open")?.choose()
            #expect(browser.presentation == .offline(gone.id))
            #expect(model.message == nil && model.unavailableRolls.contains(gone.id))
            entries.entry("roll.preview")?.choose()
            #expect(browser.presentation == .preview(gone.id, index: 0))

            entries.entry("roll.remove")?.choose()
            #expect(browser.presentation == .remove(gone.id))
            #expect(model.library.contains { $0.id == gone.id })
            let recents = model.recents
            let removal = try #require(model.removeLibraryRollWithUndo(id: gone.id))
            #expect(model.library.map(\.name) == ["Saturday market"] && model.unavailableRolls.isEmpty)
            #expect(model.recents.map(\.name) == ["Other"])
            #expect(BookmarkStore(file: model.bookmarks.file, securityScoped: false).rolls.map(\.name) == ["Saturday market"])
            await model.restoreLibraryRoll(removal)?.value
            #expect(model.library.contains(gone))
            #expect(model.recents == recents)
            #expect(model.unavailableRolls == [gone.id])
            #expect(model.rollCovers[gone.id]?.count == 1)
            let reopened = BookmarkStore(file: model.bookmarks.file, securityScoped: false)
            #expect(reopened.rolls == model.library && reopened.recents == recents)
        }
    }

    @Test(arguments: [false, true])
    func undoRespectsAFolderAlreadyAddedBackToRolls(moved: Bool) async throws {
        try await Self.withModel { model, roll, _ in
            await model.open(roll)
            let original = try #require(model.openLibraryRoll)
            let removed = try #require(model.removeLibraryRollWithUndo(id: original.id))
            let destination = moved ? roll.deletingLastPathComponent().appendingPathComponent("Relocated") : roll
            if moved { try FileManager.default.moveItem(at: roll, to: destination) }
            let added = try #require(model.bookmarks.addRoll(destination, name: "New name", origin: .inPlace))
            model.library = model.bookmarks.rolls
            await model.restoreLibraryRoll(removed)?.value
            #expect(model.library == [added])
            #expect(model.bookmarks.rolls == [added])
            #expect(model.bookmarks.recents.isEmpty)
            #expect(model.message == "This folder is already in Rolls.")
        }
    }

    @Test func showInFinderShowsALibraryRollThatIsThere() async throws {
        try await Self.withModel { model, roll, other in
            await model.open(other)
            await model.open(roll)
            let entry = try #require(model.library.first { $0.name == "Other" })
            let kept = FinderReveal.show
            defer { FinderReveal.show = kept }
            var shown: [URL] = []
            FinderReveal.show = { shown += $0 }
            model.showLibraryRollInFinder(id: entry.id)
            #expect(shown.map(\.canonicalPath) == [other.canonicalPath])
            #expect(!model.unavailableRolls.contains(entry.id) && model.message == nil)
        }
    }

    @Test func cachedLibraryRollFollowsVolumeAvailabilityWithoutOpening() async throws {
        try await Self.withModel { model, roll, _ in
            let entry = try #require(model.bookmarks.addRoll(roll, origin: .inPlace))
            model.library = model.bookmarks.rolls
            let context = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                                 space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            let cover = try #require(context.makeImage())
            model.rollCovers[entry.id] = [.init(thumbnail: cover)]

            try FileManager.default.removeItem(at: roll)
            let changes = NSWorkspace.shared.notificationCenter
            model.watchCards()
            defer { model.volumeObservers.forEach { changes.removeObserver($0) } }

            for _ in 0..<100 where !model.unavailableRolls.contains(entry.id) {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(model.unavailableRolls == [entry.id])
            #expect(model.message == nil)

            model.openLibraryRoll(id: entry.id)
            #expect(model.message == RollModel.unavailableText(entry))
            try FileManager.default.createDirectory(at: roll, withIntermediateDirectories: true)
            changes.post(name: NSWorkspace.didMountNotification, object: nil,
                         userInfo: [NSWorkspace.volumeURLUserInfoKey: roll.deletingLastPathComponent()])

            for _ in 0..<100 where model.unavailableRolls.contains(entry.id) {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(model.unavailableRolls.isEmpty)
            #expect(model.message == nil)
            #expect(model.roll == nil)
            #expect(model.rollCovers[entry.id]?.first?.thumbnail === cover)

            try FileManager.default.removeItem(at: roll)
            changes.post(name: NSWorkspace.didUnmountNotification, object: nil,
                         userInfo: [NSWorkspace.volumeURLUserInfoKey: roll.deletingLastPathComponent()])
            for _ in 0..<100 where !model.unavailableRolls.contains(entry.id) {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(model.unavailableRolls == [entry.id])
            #expect(model.rollCovers[entry.id]?.first?.thumbnail === cover)
        }
    }

    @Test func removingTheOpenRollLeavesItOpenUntilItOpensAgain() async throws {
        try await Self.withModel { model, roll, other in
            await model.open(other)
            await model.open(roll)
            let id = try #require(model.openLibraryRoll?.id)
            model.removeLibraryRoll(id: id)
            #expect(model.library.map(\.name) == ["Other"] && model.roll?.name == "Roll" && model.openLibraryRoll == nil)
            await model.open(roll)
            #expect(Set(model.library.map(\.name)) == ["Roll", "Other"])
        }
    }

    @Test func aRollOutOfReachSaysWhichDriveItIsOn() {
        let roll = BookmarkStore.LibraryRoll(id: UUID(), path: "/Volumes/T7 Shield/Titos", name: "Titos", bookmark: Data(), origin: .inPlace,
                                             source: nil, volume: "T7 Shield", added: Date(), opened: nil, firstCapture: nil, frameCount: nil)
        #expect(RollModel.unavailableText(roll) == "Titos is on \u{201C}T7 Shield\u{201D}, which is not connected")
        var local = roll
        local.volume = nil
        #expect(RollModel.unavailableText(local) == "Titos is not available")
    }

    @Test func theCentreAnswersADropFirstThenARead() async throws {
        try await Self.withModel { model, _, _ in
            #expect(model.openRollHero == .ready)
            model.isDropTargeted = true
            #expect(model.openRollHero == .dropTargeted)
            model.isDropTargeted = false
            #expect(model.openRollHero == .ready)
        }
    }

    @Test func anOpenThatGivesNoRollSaysWhyWithTheWayOn() async throws {
        try await Self.withModel(raws: 0) { model, roll, other in
            await model.open(roll)
            #expect(model.roll == nil)
            #expect(model.message == "No ARW files in Roll")
            #expect(model.openRollMessageHint == "Choose another folder, or drop one here.")
            #expect(model.rollNoticeMessage == nil)
            await model.open(other)
            #expect(model.message == nil)
            #expect(!model.open([other.appendingPathComponent("DSC1.ARW")]))
            #expect(model.rollNoticeMessage == "Drop a folder or a card, not single files")
            #expect(model.openRollMessageHint == nil)
        }
    }

    @Test func unreadableRawsAreANoticeClosedForThoseFilesOnly() async throws {
        try await Self.withModel(raws: 2, junk: 2) { model, roll, other in
            await model.open(roll)
            #expect(model.roll?.frames.count == 2)
            #expect(model.unreadableNotice == "2 raw files could not be read")
            model.dismissUnreadableNotice()
            #expect(model.unreadableNotice == nil)
            await model.open(roll)
            #expect(model.unreadableNotice == nil)
            await model.open(other)
            #expect(model.unreadableNotice == nil)
            try Data("not a raw either".utf8).write(to: roll.appendingPathComponent("BAD3.ARW"))
            await model.open(roll)
            #expect(model.unreadableNotice == "3 raw files could not be read")
        }
    }

    @Test func oneUnreadableRawIsSaidInTheSingular() async throws {
        try await Self.withModel(raws: 1, junk: 1) { model, roll, _ in
            await model.open(roll)
            #expect(model.unreadableNotice == "1 raw file could not be read")
        }
    }

    @Test func aCardOfferWaitsForADevelopToOpen() async throws {
        try await Self.withModel { model, _, _ in
            #expect(!model.canOpenOfferedCard)
            let card = Card(volume: URL(fileURLWithPath: "/Volumes/OPEN-ROLL-TEST", isDirectory: true), name: "Untitled", rawCount: 214)
            model.cards.append(card)
            #expect(model.offeredCard == card)
            #expect(RollModel.offerText(card) == "Card Untitled, 214 frames")
            #expect(model.canOpenOfferedCard)
            model.developPhase = .developing(DevelopProgress(total: 4))
            #expect(!model.canOpenOfferedCard)
            model.developPhase = .idle
            model.dismissCard(card)
            #expect(model.offeredCard == nil)
        }
    }

    @Test func opensCloseTheImportRollSheet() async throws {
        try await Self.withModel { model, roll, other in
            model.showImportSource()
            #expect(model.isImportSourceShown)
            await model.open(other)
            #expect(!model.isImportSourceShown)
        }
    }

    @Test func aNoticeAboutTheRollOpenNowReadsItAgain() async throws {
        try await Self.withModel { model, roll, other in
            await model.open(roll)
            let id = try #require(model.openLibraryRoll?.id)
            model.importNotice = ImportNotice(roll: id, folder: roll, copied: 1, left: 0, source: "Roll", isFolder: true, ejectable: nil)
            #expect(model.importNoticeIsOpenRoll)
            #expect(model.importNotice?.ejectName == nil)
            try Self.writeHeader(roll.appendingPathComponent("DSC3.ARW"))
            model.openImportedRoll()
            for _ in 0..<500 where !(model.roll?.frames.count == 3 && !model.isScanning) {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(model.roll?.frames.count == 3)
            #expect(model.importNotice == nil)
        }
    }

    @Test func aNoticeAboutAnotherRollOpensIt() async throws {
        try await Self.withModel { model, roll, other in
            await model.open(other)
            let otherID = try #require(model.openLibraryRoll?.id)
            await model.open(roll)
            model.importNotice = ImportNotice(roll: otherID, folder: other, copied: 1, left: 0, source: "Other", isFolder: true, ejectable: nil)
            #expect(!model.importNoticeIsOpenRoll)
            model.openImportedRoll()
            for _ in 0..<500 where !(model.roll?.folder.canonicalPath == other.canonicalPath && !model.isScanning) {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(model.roll?.folder.canonicalPath == other.canonicalPath)
            #expect(model.importNotice == nil)
        }
    }

    @Test func importSourceDefaultsToAnEligibleCard() async throws {
        try await Self.withModel { model, _, _ in
            let readable = Card(volume: URL(fileURLWithPath: "/Volumes/READABLE"), name: "Readable", rawCount: 24)
            let unreadable = Card(volume: URL(fileURLWithPath: "/Volumes/UNREADABLE"), name: "Unreadable", rawCount: nil)
            #expect(model.initialImportCard == nil)
            model.cards = [readable, unreadable]
            #expect(model.offeredCard == unreadable)
            #expect(model.initialImportCard == readable)
            #expect(model.initialImportCard.map { model.canImport($0) } == true)
            model.cards = [unreadable]
            #expect(model.initialImportCard == nil)
            model.cards = [unreadable, readable]
            #expect(model.initialImportCard == readable)
            model.importedCards.insert(readable.volume.canonicalPath)
            #expect(model.initialImportCard == nil)
        }
    }

    @Test func frameCounts() {
        #expect(RollModel.framesText(1) == "1 frame")
        #expect(RollModel.framesText(24) == "24 frames")
    }

    @Test func selectRailRollsOnlyScrollsToTopWhenRollsIsAlreadyShown() async throws {
        try await Self.withModel { model, roll, _ in
            await model.open(roll)
            #expect(model.workspacePage == .roll)
            let start = model.rollsTopRequests
            model.selectRailRolls()
            #expect(model.workspacePage == .rolls)
            #expect(model.rollsTopRequests == start)

            model.selectRailRolls()
            #expect(model.rollsTopRequests == start + 1)

            model.showImportSource()
            #expect(model.isImportSourceShown)
            let beforeImportClick = model.rollsTopRequests
            model.selectRailRolls()
            #expect(model.workspacePage == .rolls)
            #expect(model.rollsTopRequests == beforeImportClick)
        }
    }

    @Test func showRollsShortcutsOpensRollsAndDismissesImportSource() async throws {
        try await Self.withModel { model, roll, _ in
            await model.open(roll)
            #expect(model.workspacePage == .roll)
            #expect(!model.pendingRollsShortcuts)
            model.showRollsShortcuts()
            #expect(model.workspacePage == .rolls)
            #expect(model.pendingRollsShortcuts)
            model.pendingRollsShortcuts = false

            model.showImportSource()
            #expect(model.isImportSourceShown)
            model.showRollsShortcuts()
            #expect(!model.isImportSourceShown)
            #expect(model.pendingRollsShortcuts)
            model.pendingRollsShortcuts = false

            model.showRoll()
            #expect(model.workspacePage == .roll)
            model.showOnboarding()
            #expect(model.onboarding.isPresented)
            model.showRollsShortcuts()
            #expect(model.workspacePage == .roll)
            #expect(!model.pendingRollsShortcuts)
            model.onboarding.complete()
        }
    }

    @Test func requestRollsLayoutQueuesOnRollsAndAppliesDirectlyElsewhere() async throws {
        try await Self.withModel { model, roll, _ in
            let saved = AppearanceSettings.shared.rollsLayout
            defer { AppearanceSettings.shared.rollsLayout = saved }
            AppearanceSettings.shared.rollsLayout = .filmstrips

            await model.open(roll)
            #expect(model.workspacePage == .roll)
            model.requestRollsLayout(.covers)
            #expect(AppearanceSettings.shared.rollsLayout == .covers)
            #expect(model.pendingRollsLayout == nil)

            model.showWorkspacePage(.rolls)
            model.requestRollsLayout(.filmstrips)
            #expect(model.pendingRollsLayout == .filmstrips)
            #expect(AppearanceSettings.shared.rollsLayout == .covers)

            #expect(model.menuState.rollsLayout == .covers)
            AppearanceSettings.shared.rollsLayout = .filmstrips
            #expect(model.menuState.rollsLayout == .filmstrips)
        }
    }

    @Test func rollsResultsSummaryCountsRollsAndFrames() {
        #expect(RollsResults(months: [], count: 0, frames: 0).summary == "0 rolls · 0 frames")
        #expect(RollsResults(months: [], count: 1, frames: 1).summary == "1 roll · 1 frame")
        #expect(RollsResults(months: [], count: 2, frames: 1054).summary == "2 rolls · \(1054.formatted()) frames")
        #expect(RollsResults(months: [], count: 2, frames: 0).summary == "2 rolls")
    }
}

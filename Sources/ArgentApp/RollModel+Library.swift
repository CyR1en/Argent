import AppKit
import ArgentCore
import ArgentRoll
import Foundation
import os

struct ImportDrive: Identifiable, Equatable {
    let volume: URL
    let name: String

    var id: URL { volume }
}

struct ImportEjectTarget: Equatable {
    let volume: URL
    let id: String
    let name: String

    init(volume: URL, id: String) {
        self.volume = volume
        self.id = id
        name = (try? volume.resourceValues(forKeys: [.volumeLocalizedNameKey]).volumeLocalizedName) ?? volume.lastPathComponent
    }

    static func volumeID(at url: URL) -> String? {
        let fresh = URL(fileURLWithPath: url.path, isDirectory: true)
        let values = try? fresh.resourceValues(forKeys: [.volumeURLKey, .volumeUUIDStringKey])
        guard values?.volume?.path == fresh.path else { return nil }
        return values?.volumeUUIDString
    }
}

struct ImportNotice: Equatable {
    let id = UUID()
    let roll: UUID?
    let folder: URL
    var rollCount: Int = 1
    let copied: Int
    let left: Int
    private(set) var alreadyInRoll = 0
    let source: String
    let isFolder: Bool
    var ejectable: ImportEjectTarget?

    var ejectName: String? { ejectable?.name }

    @MainActor var text: String {
        let destination = rollCount > 1 ? "\(rollCount) rolls" : folder.lastPathComponent
        var parts = ["\(RollModel.framesText(copied)) imported into \(destination)"]
        if left > 0 { parts.append("\(left) left \(isFolder ? "in the folder" : "on the card")") }
        if alreadyInRoll > 0 { parts.append("\(alreadyInRoll) already in a roll") }
        return parts.joined(separator: " · ")
    }
}

extension RollModel {
    private static let libraryLog = Logger(subsystem: "camera.argent.Argent", category: "library")

    func libraryRolls(matching filter: String = "", oldestFirst: Bool = false) -> [BookmarkStore.LibraryRoll] {
        let matched = librarySearch.filter(library, matching: filter)
        return matched.sorted { $0.date == $1.date ? $0.added > $1.added : oldestFirst ? $0.date < $1.date : $0.date > $1.date }
    }

    var openLibraryRoll: BookmarkStore.LibraryRoll? {
        guard let path = roll?.folder.canonicalPath else { return nil }
        return library.first { $0.path == path }
    }

    var libraryFrameCount: Int { library.reduce(0) { $0 + ($1.framesShown ?? 0) } }

    func openLibraryRoll(id: UUID, onUnavailable: (() -> Void)? = nil) {
        guard let entry = bookmarks.roll(id: id) else { return }
        if entry.path == roll?.folder.canonicalPath {
            showRoll()
            return
        }
        guard let folder = bookmarks.resolve(entry) else {
            unavailableRolls.insert(id)
            if let onUnavailable {
                if message == Self.unavailableText(entry) { message = nil }
                onUnavailable()
            } else {
                message = Self.unavailableText(entry)
            }
            return
        }
        unavailableRolls.remove(id)
        library = bookmarks.rolls
        Task { await open(folder) }
    }

    static func unavailableText(_ roll: BookmarkStore.LibraryRoll) -> String {
        if let volume = roll.volume { return "\(roll.name) is on \u{201C}\(volume)\u{201D}, which is not connected" }
        return "\(roll.name) is not available"
    }

    static func joinsLibrary(_ folder: URL) -> Bool {
        let isVolume = (try? folder.resourceValues(forKeys: [.isVolumeKey]).isVolume) == true
        return !(isVolume && CardScanner.isCardLike(folder)) && !BookmarkStore.isVolumeRoot(folder.canonicalPath)
    }

    private nonisolated static func coverImage(for frame: Frame) -> CGImage? {
        guard let snapshot = FrameHeaders.shared.current(frame),
              let range = snapshot.frame.info.preview,
              let image = try? EmbeddedJPEG.image(at: range, in: snapshot.frame.baseURL, maxPixelSize: RollCoverStore.pixelSize,
                                                  orientation: snapshot.frame.info.orientation),
              snapshot.isCurrent
        else { return nil }
        return image
    }

    func noteInLibrary(_ roll: Roll) {
        guard Self.joinsLibrary(roll.folder) else { return }
        guard let entry = bookmarks.addRoll(roll.folder, origin: .inPlace) else {
            Self.libraryLog.error("no bookmark for roll \(roll.folder.path, privacy: .public)")
            return
        }
        let first = roll.frames.compactMap(\.info.captureDate).min()
        bookmarks.updateRoll(id: entry.id) {
            $0.opened = Date()
            $0.count(raws: roll.rawCount, shown: roll.frames.count)
            $0.firstCapture = first ?? $0.firstCapture
        }
        unavailableRolls.remove(entry.id)
        library = bookmarks.rolls
        let id = entry.id, store = coverStore
        let hasCovers = !(rollCovers[id]?.isEmpty ?? true)
        let wantsUpgrade = coverUpgradesNeeded.contains(id)
        guard (!hasCovers || wantsUpgrade), !coverReads.contains(id) else { return }
        let picked = RollCoverStore.spread(roll.frames.count, RollCoverStore.count).map { roll.frames[$0] }
        if wantsUpgrade {
            readCovers(for: id) { picked.compactMap { Self.coverImage(for: $0) } }
            return
        }
        coverReads.insert(id)
        let generation = store.beginRead(for: id)
        Task {
            let cached = await Task.detached(priority: .utility) {
                let kept = store.covers(for: id)
                return (kept: kept, needsUpgrade: !kept.isEmpty && store.needsUpgrade(for: id))
            }.value
            guard store.isCurrent(generation, for: id) else { return }
            coverReads.remove(id)
            if !cached.kept.isEmpty { rollCovers[id] = cached.kept }
            if cached.needsUpgrade { coverUpgradesNeeded.insert(id) }
            guard cached.kept.isEmpty || cached.needsUpgrade else { return }
            readCovers(for: id) { picked.compactMap { Self.coverImage(for: $0) } }
        }
    }

    func refreshLibraryAvailability() {
        libraryAvailabilityTask?.cancel()
        let entries = library
        guard !entries.isEmpty else { return }
        libraryAvailabilityTask = Task { [weak self, bookmarks] in
            let unavailable = await bookmarks.unavailableRolls(in: entries)
            guard !Task.isCancelled, let self else { return }
            let checked = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.bookmark) })
            let current = Set(library.filter { checked[$0.id] == $0.bookmark }.map(\.id))
            let recovered = unavailableRolls.intersection(current).subtracting(unavailable)
            let updated = unavailableRolls.subtracting(current).union(unavailable.intersection(current))
            if updated != unavailableRolls { unavailableRolls = updated }
            if let message, library.contains(where: { recovered.contains($0.id) && Self.unavailableText($0) == message }) {
                self.message = nil
            }
            for id in recovered where rollCovers[id]?.isEmpty == true { rollCovers[id] = nil }
            if !recovered.isEmpty {
                loadLibraryCovers()
                for id in recovered where coverUpgradesNeeded.contains(id) {
                    _ = readFolderCovers(id)
                }
            }
        }
    }

    @discardableResult
    func loadLibraryCovers(oldestFirst: Bool = false) -> Task<Void, Never> {
        let store = coverStore
        let entries = libraryRolls(oldestFirst: oldestFirst).filter { rollCovers[$0.id] == nil && !coverReads.contains($0.id) }
        let reads = entries.map { entry in
            coverReads.insert(entry.id)
            let id = entry.id, generation = store.beginRead(for: entry.id)
            let read = Task {
                let cached = await Task.detached(priority: .utility) {
                    let kept = store.covers(for: id)
                    return (kept: kept, needsUpgrade: !kept.isEmpty && store.needsUpgrade(for: id))
                }.value
                guard store.isCurrent(generation, for: id) else { return false }
                coverReads.remove(id)
                if !cached.kept.isEmpty || rollCovers[id] == nil { rollCovers[id] = cached.kept }
                if cached.needsUpgrade { coverUpgradesNeeded.insert(id) }
                return cached.kept.isEmpty || cached.needsUpgrade
            }
            return (id, generation, read)
        }
        let load = Task {
            var scans: [Task<Void, Never>] = []
            for (id, generation, cacheRead) in reads {
                let needsScan = await cacheRead.value
                guard store.isCurrent(generation, for: id) else { continue }
                if needsScan, !unavailableRolls.contains(id), let scan = readFolderCovers(id) {
                    scans.append(scan)
                }
            }
            return scans
        }
        libraryCoverPreparation = load
        return Task { for scan in await load.value { await scan.value } }
    }

    private func readFolderCovers(_ id: UUID) -> Task<Void, Never>? {
        guard let entry = bookmarks.roll(id: id), !coverReads.contains(id),
              let folder = bookmarks.resolve(entry) else { return nil }
        coverReads.insert(id)
        let store = coverStore
        let generation = store.beginRead(for: id), reader = libraryCoverReader
        let scan = queueCoverScan {
            guard store.isCurrent(generation, for: id) else { return nil }
            return await Task.detached(priority: .utility) { () -> RollCoverStore.Read? in
                let accessing = folder.startAccessingSecurityScopedResource()
                defer { if accessing { folder.stopAccessingSecurityScopedResource() } }
                guard FileManager.default.fileExists(atPath: folder.path) else { return nil }
                guard store.isCurrent(generation, for: id) else { return nil }
                return reader(folder)
            }.value
        }
        return Task(priority: .utility) {
            let read = await scan.value
            let batch = await Self.prepareCovers(in: store, for: id, generation: generation) { read?.covers ?? [] }
            guard publishCovers(batch, for: id, generation: generation), let read else { return }
            bookmarks.updateRoll(id: id) {
                $0.count(raws: read.frameCount, shown: read.shownFrameCount)
                $0.firstCapture = $0.firstCapture ?? read.firstCapture
            }
            library = bookmarks.rolls
        }
    }

    static let coverScanLimit = 6

    @discardableResult
    private func queueCoverScan(_ operation: @escaping @MainActor () async -> RollCoverStore.Read?) -> Task<RollCoverStore.Read?, Never> {
        let (finished, signal) = AsyncStream<RollCoverStore.Read?>.makeStream()
        pendingCoverScans.append {
            Task {
                let read = await operation()
                self.activeCoverScans -= 1
                signal.yield(read)
                signal.finish()
                self.startCoverScans()
            }
        }
        startCoverScans()
        return Task {
            for await read in finished { return read }
            return nil
        }
    }

    private func startCoverScans() {
        while activeCoverScans < Self.coverScanLimit, !pendingCoverScans.isEmpty {
            activeCoverScans += 1
            pendingCoverScans.removeFirst()()
        }
    }

    private enum CoverBatch: Sendable {
        case empty
        case committed([RollCoverStore.Cover])
        case fallback([RollCoverStore.Cover])
    }

    @concurrent private nonisolated static func prepareCovers(
        in store: RollCoverStore, for id: UUID, generation: UUID, _ make: @Sendable () -> [CGImage]
    ) async -> CoverBatch {
        guard !Task.isCancelled, store.isCurrent(generation, for: id) else { return .empty }
        let images = make()
        guard !images.isEmpty else { return .empty }
        if let kept = store.keep(images, for: id, generation: generation) { return .committed(kept) }
        guard !Task.isCancelled, store.isCurrent(generation, for: id) else { return .empty }
        return .fallback(images.map { .init(thumbnail: RollCoverStore.thumbnail($0)) })
    }

    @discardableResult
    private func publishCovers(_ batch: CoverBatch, for id: UUID, generation: UUID) -> Bool {
        guard coverStore.isCurrent(generation, for: id) else { return false }
        coverReads.remove(id)
        switch batch {
        case .empty:
            guard !Task.isCancelled else { return false }
            if rollCovers[id] == nil { rollCovers[id] = [] }
        case .committed(let kept):
            coverUpgradesNeeded.remove(id)
            rollCovers[id] = kept
        case .fallback(let thumbnails):
            guard !Task.isCancelled else { return false }
            coverUpgradesNeeded.insert(id)
            if (rollCovers[id] ?? []).allSatisfy({ $0.source == nil }) { rollCovers[id] = thumbnails }
        }
        return true
    }

    @discardableResult
    func readCovers(for id: UUID, superseding: Bool = false, _ make: @escaping @Sendable () -> [CGImage]) -> Task<Void, Never>? {
        guard superseding || !coverReads.contains(id) else { return nil }
        coverReads.insert(id)
        let store = coverStore
        let generation = store.beginRead(for: id)
        return Task(priority: .utility) {
            let batch = await Self.prepareCovers(in: store, for: id, generation: generation, make)
            publishCovers(batch, for: id, generation: generation)
        }
    }

    func renameLibraryRoll(id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        renamingRoll = nil
        guard !trimmed.isEmpty else { return }
        bookmarks.updateRoll(id: id) { $0.name = trimmed }
        library = bookmarks.rolls
        if openLibraryRoll?.id == id {
            let suggested = developRollName
            if chosenDevelopFolder != nil { developFolder.rollName = suggested }
            quickDevelop?.folder.rollName = suggested
        }
    }

    struct RemovedLibraryRoll {
        let undoID = UUID()
        let entry: BookmarkStore.LibraryRoll
        let recent: BookmarkStore.Recent?
        let history: ImportHistoryStore.RollRemoval
        let savedCovers: RollCoverStore.RemovedCovers
        let covers: [CGImage]
        let neededCoverUpgrade: Bool
        let wasOffline: Bool
    }

    func removeLibraryRollWithUndo(id: UUID) -> RemovedLibraryRoll? {
        guard !isQuitting, let entry = bookmarks.roll(id: id) else { return nil }
        let removed = RemovedLibraryRoll(entry: entry, recent: bookmarks.recents.first { $0.path == entry.path },
                                         history: importHistory.removal(of: id), savedCovers: coverStore.setAsideForUndo(id),
                                         covers: rollCovers[id]?.map(\.thumbnail) ?? [],
                                         neededCoverUpgrade: coverUpgradesNeeded.contains(id),
                                         wasOffline: unavailableRolls.contains(id))
        forgetLibraryRoll(entry, undo: removed)
        return removed
    }

    @discardableResult
    func restoreLibraryRoll(_ removed: RemovedLibraryRoll) -> Task<Void, Never>? {
        let id = removed.undoID
        guard !isQuitting else { return nil }
        if let pending = rollRestorations[id] { return pending }
        let restore = Task {
            defer { rollRestorations[id] = nil }
            await restoreRemovedRoll(removed)
        }
        rollRestorations[id] = restore
        return restore
    }

    func finishRollRestorations() async {
        while let pending = rollRestorations.values.first { await pending.value }
    }

    private func restoreRemovedRoll(_ removed: RemovedLibraryRoll) async {
        let id = removed.entry.id
        guard await bookmarks.restoreRoll(removed.entry, recent: removed.recent) else {
            message = "This folder is already in Rolls."
            return
        }
        if rollsForgottenDuringImportLookup.removeValue(forKey: id) == nil {
            removed.history.undo()
        }
        if removed.wasOffline { unavailableRolls.insert(id) }
        removed.savedCovers.restore()
        library = bookmarks.rolls
        recents = bookmarks.recents
        let covers = removed.covers
        guard !covers.isEmpty else {
            loadLibraryCovers()
            return
        }
        rollCovers[id] = covers.map(RollCoverStore.Cover.init(thumbnail:))
        let store = coverStore, generation = store.beginRead(for: id)
        coverReads.insert(id)
        let (saved, stale) = await Task.detached(priority: .utility) {
            let saved = store.covers(for: id)
            if saved.isEmpty {
                store.keep(covers, for: id, generation: generation, replacing: false)
            }
            return (saved, saved.count < covers.count || store.needsUpgrade(for: id))
        }.value
        guard store.isCurrent(generation, for: id) else { return }
        coverReads.remove(id)
        guard !Task.isCancelled else { return }
        if saved.count >= covers.count { rollCovers[id] = saved }
        if stale || removed.neededCoverUpgrade {
            coverUpgradesNeeded.insert(id)
            if !unavailableRolls.contains(id) { _ = readFolderCovers(id) }
        }
    }

    func removeLibraryRoll(id: UUID) {
        guard let entry = bookmarks.roll(id: id) else { return }
        forgetLibraryRoll(entry, undo: nil)
    }

    private func forgetLibraryRoll(_ entry: BookmarkStore.LibraryRoll, undo: RemovedLibraryRoll?) {
        let id = entry.id
        let removal = undo?.history ?? importHistory.removal(of: id)
        bookmarks.removeRoll(id: id, deferringCoverRemoval: undo != nil)
        bookmarks.removeRecent(path: entry.path)
        if importLookupFrameCount != nil {
            rollsForgottenDuringImportLookup[id] = removal
        } else {
            removal.apply()
        }
        if undo == nil { coverStore.remove(id) }
        forgetLoadedCovers(id)
        unavailableRolls.remove(id)
        library = bookmarks.rolls
        recents = bookmarks.recents
        if importNotice?.roll == id { importNotice = nil }
    }

    func invalidateLibraryCovers(_ id: UUID) {
        coverStore.remove(id)
        forgetLoadedCovers(id)
    }

    private func forgetLoadedCovers(_ id: UUID) {
        coverReads.remove(id)
        coverUpgradesNeeded.remove(id)
        rollCovers[id] = nil
    }

    func showLibraryRollInFinder(id: UUID) {
        guard let entry = bookmarks.roll(id: id) else { return }
        guard let folder = bookmarks.resolve(entry) else {
            message = Self.unavailableText(entry)
            unavailableRolls.insert(id)
            return
        }
        library = bookmarks.rolls
        let accessing = folder.startAccessingSecurityScopedResource()
        defer { if accessing { folder.stopAccessingSecurityScopedResource() } }
        guard FileManager.default.fileExists(atPath: folder.path) else {
            message = Self.unavailableText(entry)
            unavailableRolls.insert(id)
            return
        }
        unavailableRolls.remove(id)
        FinderReveal.show([folder])
    }

    var importFraction: Double? {
        guard case .copying(_, _, let done, let total) = importSession, total > 0 else { return nil }
        return Double(done) / Double(total)
    }

    func showImportSource() {
        guard canShowImportSource, !onboarding.isPresented else { return }
        showWorkspacePage(.rolls)
        refreshDrives()
        isImportSourceShown = true
    }

    var canShowImportSource: Bool { !isDeveloping && importSession == .idle }

    var importSourceHelp: String {
        if isDeveloping { return "Import a roll when the develop is done" }
        if importSession != .idle { return "Import another roll when this import is done" }
        return "Copy a card's or a folder's frames into a new roll. Command-I."
    }

    func refreshDrives() {
        let cards = Set(cards.map { $0.volume.canonicalPath })
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
        drives = volumes.filter { CardScanner.isCardLike($0) && !cards.contains($0.canonicalPath) && CardScanner.card(on: $0) == nil }.map { volume in
            ImportDrive(volume: volume, name: (try? volume.resourceValues(forKeys: [.volumeLocalizedNameKey]).volumeLocalizedName)
                            ?? volume.lastPathComponent)
        }
    }

    func chooseImportFolder(at directory: URL? = nil) {
        isImportSourceShown = false
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Import"
        panel.message = "Choose a folder of ARW files to import as a roll"
        panel.directoryURL = directory
        panel.begin { response in
            guard response == .OK, let folder = panel.url else { return }
            MainActor.assumeIsolated { self.startImport(folder: folder) }
        }
    }

    func chooseExistingFolder() {
        isImportSourceShown = false
        isImporting = true
    }

    func openImportedRoll() {
        guard let id = importNotice?.roll, let entry = bookmarks.roll(id: id) else { return }
        guard entry.path == roll?.folder.canonicalPath else {
            importNotice = nil
            openLibraryRoll(id: id)
            return
        }
        guard !isDeveloping else { return }
        importNotice = nil
        guard let folder = bookmarks.resolve(entry) else {
            message = Self.unavailableText(entry)
            unavailableRolls.insert(id)
            return
        }
        Task { await open(folder) }
    }

    var importNoticeIsOpenRoll: Bool { importNotice?.roll != nil && importNotice?.roll == openLibraryRoll?.id }

    @discardableResult
    func ejectImportSource() -> Task<Void, Never>? {
        guard let notice = importNotice, let target = notice.ejectable else { return nil }
        return ejectImportSource(target) { ejected in
            guard self.importNotice?.id == notice.id else { return }
            if ejected { self.importNotice = nil } else { self.importNotice?.ejectable = nil }
        }
    }

    func ejectImportSource(_ target: ImportEjectTarget, finished: @escaping (Bool) -> Void = { _ in }) -> Task<Void, Never> {
        enum Outcome: Sendable {
            case refused, ejected, failed(String)
        }
        return Task {
            let outcome = await Task.detached(priority: .userInitiated) { [importVolumeID, ejectVolume] () -> Outcome in
                guard importVolumeID(target.volume) == target.id else { return .refused }
                do {
                    try ejectVolume(target.volume)
                    return .ejected
                } catch {
                    return .failed(error.localizedDescription)
                }
            }.value
            switch outcome {
            case .refused:
                finished(false)
            case .ejected:
                finished(true)
            case .failed(let failure):
                message = "Could not eject \(target.name): \(failure)"
            }
        }
    }

    static func ejectableVolume(of url: URL) -> URL? {
        let fresh = URL(fileURLWithPath: url.path)
        guard let volume = try? fresh.resourceValues(forKeys: [.volumeURLKey]).volume, CardScanner.isCardLike(volume) else { return nil }
        return volume
    }
}

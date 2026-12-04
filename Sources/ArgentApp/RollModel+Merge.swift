import AppKit
import ArgentCore
import ArgentRoll
import CryptoKit
import Foundation
import os

// MARK: - What the roll's side of a merge keeps

/// A bracket found in the open roll from its frames' headers (`BracketFinder`, docs/bracket-merge-plan.md, 4.1): frames of
/// one scene taken moments apart at different exposures. What the sheet marks and the notice counts; whether the frames
/// show one scene is the merge dialog's to check, on pixels.
struct RollBracket: Sendable, Hashable {
    /// Its frames, by file, in capture order.
    let frames: [URL]
    /// The base: the frame a merge of it takes its exposure, moment and framing from.
    let base: URL
    /// Each frame's exposure over the base's, in stops, from headers, in the order of `frames`.
    let stops: [Double]

    var count: Int { frames.count }
    /// Its frames' file names, by which Not now keeps it (`BracketOfferStore`).
    var names: [String] { frames.map(\.lastPathComponent) }
}

/// How a cell of the sheet is marked as part of a bracket: a square bracket at its well's leading edge when it is the
/// bracket's first frame, at its trailing edge when it is the last, and both on a merged frame, which is a bracket in one
/// cell. `count` is the bracket's frames, for VoiceOver; 0 for a frame in none.
struct SheetBracketMark: Equatable {
    var leading = false
    var trailing = false
    var count = 0

    static let none = SheetBracketMark()
}

/// A merge asked for, which the merge dialog shows (docs/bracket-merge-plan.md, 4.2): the frames of a Merge Selected
/// Frames…, the brackets of a Merge Brackets…, or the merged frame of an Edit Merge…. Set by `beginMerge`,
/// `beginMergeBrackets` and `beginEditMerge`, and let go with `endMerge`; nothing on the roll's side presents it.
enum MergeSession: Equatable {
    case frames([URL])
    case brackets([RollBracket])
    case edit(URL)
}

/// What the menu bar needs of merging, for the frames selected and the roll (`RollModel.mergeFacts`): whether each item can
/// act, and when one cannot, why, for its help tag. Set only when a fact changes, as `SelectionFlag` is.
struct MergeFacts: Equatable {
    var canMergeSelection = false
    var mergeSelectionHelp: String?
    var canMergeBrackets = false
    var mergeBracketsHelp: String?
    /// The frame selected, or open, is one merged frame: Show RAW in Finder shows its RAW files, and Edit Merge… and
    /// Separate Frames are for it.
    var isMergedSelected = false
    var canEditMerge = false
    var canSeparate = false
    var mergedHelp: String?
}

/// Frames about to arrive in the open roll (`RollModel.replaceFrames`), read away from the main actor as `open` reads a
/// roll's: each frame at its header as its files are now, the version that header was read from, every file's stamp for
/// the watcher, and what the frames' recipes give, checked against their raws as they are now.
struct FrameArrivals: Sendable {
    var frames: [Frame]
    /// The version each frame's header was read from; none for a frame whose header could not be read.
    var sources: [URL: SourceStamp] = [:]
    /// Each frame's files' stamps, a merged frame's members too, as the watcher compares them (`watchSources`).
    var seen: [URL: SourceStamp] = [:]
    var restored = RestoredRoll(frames: [], recipes: [])

    /// Reads `frames` as they arrive. No raw is read whole: a recipe's measurement comes back only for a raw whose version
    /// `SourceDigests` already knows, as when a roll opens.
    nonisolated static func read(_ frames: [Frame], library: URL) -> FrameArrivals {
        var arrivals = FrameArrivals(frames: [])
        for frame in frames {
            for url in frame.sourceURLs { arrivals.seen[url] = SourceStamp.of(url) }
            guard let header = FrameHeaders.shared.current(frame) else {
                arrivals.frames.append(frame)
                continue
            }
            arrivals.frames.append(header.frame)
            arrivals.sources[frame.url] = header.source
            arrivals.seen[frame.url] = header.source
        }
        arrivals.restored = RestoredRoll(frames: arrivals.frames,
                                         checked: RecipeStore.checked(for: arrivals.frames, library: library, check: .knownOnly))
        return arrivals
    }
}

/// The roll's side of merging (RollModel+Merge), kept apart from the model's other state: the brackets found, the merge
/// asked for, the notices' answers and what the menu bar reads.
@MainActor @Observable final class MergeState {
    /// The brackets found among the open roll's ordinary frames, in capture order; none on a card opened where it is.
    fileprivate(set) var brackets: [RollBracket] = []
    /// The merge asked for and not yet over, for the merge dialog to present.
    fileprivate(set) var session: MergeSession?
    /// The brackets the roll's notice was answered Not now for, by their frames' names; `nil` until they are read for the
    /// roll open now, and the notice waits for them.
    fileprivate(set) var declined: Set<[String]>?
    /// The broken merges whose notices were closed this session, by document and member (`brokenMergeKey`).
    fileprivate(set) var dismissedBroken: Set<String> = []
    /// What the menu bar needs of merging.
    fileprivate(set) var facts = MergeFacts()

    /// The frames the brackets were found among, and the roll's folder: they are found again when either changes.
    @ObservationIgnored fileprivate var framesSeen: [Frame] = []
    @ObservationIgnored fileprivate var folderSeen: URL?
    /// The read of the roll's Not now answers, for the tests to wait on.
    @ObservationIgnored var declinedRead: Task<Void, Never>?
    /// The arrivals' recipes being read into the session (`restoreArrivals`).
    @ObservationIgnored var arrivalRestore: Task<Void, Never>?
    /// Separate Frames' file work; the tests give their own Trash.
    @ObservationIgnored var separateFile: @Sendable (URL) -> FrameFiles.Outcome = { FrameFiles.separate($0) }
    /// Frames that arrived in a settled roll and wait for their measurements to be admitted into its decision, rather than
    /// the roll balanced again (`RollModel.admitArrivals`).
    @ObservationIgnored var admissions: Set<URL> = []
}

/// The brackets a roll's notice was answered Not now for, kept by the roll's folder in the recipe library as its flags
/// are (`FlagStore`), so the notice does not come back at the next launch. A bracket is kept by its frames' file names: one
/// that changes, as when a frame leaves the roll or another arrives in it, is another bracket, and is offered. A file
/// this build cannot read reads as no answer, and is written over by the next.
struct BracketOfferStore: Sendable {
    static let format = "camera.argent.bracket-offers"

    struct Record: Codable, Equatable {
        var format = BracketOfferStore.format
        /// The file's layout.
        var version = 1
        /// Each bracket answered Not now, by its frames' names in capture order.
        var declined: [[String]]
    }

    /// The recipe library the answers are kept in; tests give their own.
    let library: URL

    var folder: URL { library.appendingPathComponent("Bracket Offers/v1", isDirectory: true) }

    /// The file kept for the roll at `roll`, named for its canonical path as a flags file is.
    func file(for roll: URL) -> URL {
        let name = SHA256.hash(data: Data(roll.canonicalPath.utf8)).map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent(name).appendingPathExtension("json")
    }

    func declined(for roll: URL) -> Set<[String]> {
        guard let data = try? Data(contentsOf: file(for: roll)), let record = try? JSONDecoder().decode(Record.self, from: data),
              record.format == Self.format, record.version == 1 else { return [] }
        return Set(record.declined)
    }

    func save(_ declined: Set<[String]>, for roll: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(Record(declined: declined.sorted { $0.lexicographicallyPrecedes($1) }))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: file(for: roll), options: .atomic)
    }
}

/// The keys of merging's menu items, in one place for the menu bar and the context menus' hints.
enum MergeKeys {
    /// Frame > Merge Selected Frames… and a menu's Merge 3 Frames…: Shift-Command-M, free in every menu.
    static let merge = KeyChord("m", [.shift, .command])
}

// MARK: - The roll's brackets

extension RollModel {
    nonisolated private static let mergeLog = Logger(subsystem: "camera.argent.Argent", category: "merge")

    /// The merge asked for and not yet over (`MergeSession`), for the merge dialog to present.
    var mergeSession: MergeSession? { merging.session }

    /// The brackets found among the roll's ordinary frames, in capture order.
    var rollBrackets: [RollBracket] { merging.brackets }

    /// The roll on screen was set: its brackets are found again when its frames or its folder changed, and its Not now
    /// answers read again for another folder. `BracketFinder` reads only headers already in hand, a few comparisons a frame
    /// (measured at 15 ms for 10,000 frames in a debug build, `MergeRollTests`, so under 2 ms for a roll of a thousand), and
    /// only when the frames change, so this runs here rather than away from the main actor.
    func noteRollFrames(from old: Roll?) {
        let folder = roll?.folder, frames = roll?.frames ?? []
        if folder != merging.folderSeen {
            merging.folderSeen = folder
            merging.declined = nil
            readDeclinedBrackets()
        } else if frames == merging.framesSeen {
            return
        }
        merging.framesSeen = frames
        let found = roll != nil && rollAllowsChangingFrames ? Self.brackets(in: frames) : []
        if found != merging.brackets { merging.brackets = found }
        noteMergeFacts()
    }

    /// The brackets among `frames`, which are in capture order: each run of ordinary frames, a merged frame ending one, as
    /// `BracketFinder` finds them in it.
    nonisolated static func brackets(in frames: [Frame]) -> [RollBracket] {
        var found: [RollBracket] = []
        var run: [Frame] = []
        func close() {
            defer { run.removeAll() }
            guard run.count >= 2 else { return }
            for bracket in BracketFinder.brackets(in: run.map(\.info)) {
                found.append(RollBracket(frames: bracket.members.map { run[$0].url }, base: run[bracket.base].url, stops: bracket.stops))
            }
        }
        for frame in frames {
            if frame.isMerged { close() } else { run.append(frame) }
        }
        close()
        return found
    }

    /// The marks the sheet draws for the brackets found, by frame: a bracket is marked while every frame of it is shown
    /// (`isShown`), which under a filter leaves a bracket split by it unmarked.
    func bracketMarks(isShown: (URL) -> Bool) -> [URL: SheetBracketMark] {
        var marks: [URL: SheetBracketMark] = [:]
        for bracket in merging.brackets where bracket.frames.allSatisfy(isShown) {
            for url in bracket.frames { marks[url] = SheetBracketMark(count: bracket.count) }
            marks[bracket.frames[0]]?.leading = true
            marks[bracket.frames[bracket.count - 1]]?.trailing = true
        }
        return marks
    }

    private func readDeclinedBrackets() {
        guard let folder = roll?.folder else { return }
        let store = BracketOfferStore(library: recipeLibrary)
        merging.declinedRead = Task { [weak self] in
            let declined = await Task.detached(priority: .utility) { store.declined(for: folder) }.value
            guard let self, roll?.folder == folder else { return }
            merging.declined = declined
        }
    }

    // MARK: Whether frames can be merged

    /// Why no merge or separation can change the roll's frames now, whatever they are; `nil` while one can. What
    /// `canChangeFrames` refuses, but in the frame view too, where Edit Merge… and Separate Frames are offered; and while
    /// a merge is open. `done` is the verb the line ends in: "merged", "separated".
    func mergeBlock(_ done: String) -> String? {
        guard roll != nil else { return "Open a roll to work with its frames" }
        if !rollAllowsChangingFrames { return "Argent never changes a card: import its frames into a roll first" }
        if importHoldsFrames { return "Frames can be \(done) when the import is done" }
        if isDeveloping { return "Frames can be \(done) when the develop is done" }
        if frameMove != nil { return "Frames are being moved" }
        if isScanning || isRestoringManual || isQuitting { return "Frames can be \(done) once the roll has opened" }
        if merging.session != nil { return "A merge is open" }
        return nil
    }

    /// Why `frames` cannot be merged, for a disabled row's help tag; `nil` when they can. By headers alone
    /// (docs/bracket-merge-plan.md, 4.2): two to nine ordinary frames of the roll, from one body and lens at one focal length,
    /// their exposures at least `BracketFinder.Settings.minSpan` apart end to end. Whether they show one scene is the merge
    /// dialog's to check.
    func mergeRefusal(_ frames: [Frame]) -> String? {
        if let block = mergeBlock("merged") { return block }
        let general = "Select frames of one scene at different exposures to merge them"
        guard frames.count >= 2, let roll, frames.allSatisfy({ roll.frames.indices.contains($0.id) && roll.frames[$0.id].url == $0.url })
        else { return general }
        guard MergeDocument.memberCounts.contains(frames.count) else { return "A merged frame takes two to nine frames" }
        if let merged = frames.first(where: \.isMerged) { return "\(merged.name) is a merged frame already" }
        guard frames.dropFirst().allSatisfy({ Self.sameSetup($0.info, frames[0].info) }) else {
            return "Select frames taken with one camera and lens at one focal length"
        }
        let exposures = frames.map { BracketFinder.exposure($0.info) }
        if let index = exposures.firstIndex(where: { $0 == nil }) { return "\(frames[index].name)’s file does not say how it was exposed" }
        let values = exposures.compactMap { $0 }
        guard let low = values.min(), let high = values.max(), high - low >= BracketFinder.Settings().minSpan else {
            return "Select frames at least a stop apart to merge them"
        }
        return nil
    }

    func canMerge(_ frames: [Frame]) -> Bool { mergeRefusal(frames) == nil }

    /// One body, one lens at one focal length, as `BracketFinder` asks of a bracket. Not one aperture: frames chosen by
    /// hand are the owner's choice, and the merge dialog's check says whether they show one scene.
    private static func sameSetup(_ a: ARWFrameInfo, _ b: ARWFrameInfo) -> Bool {
        a.model == b.model && a.lensMetadata.lensModel == b.lensMetadata.lensModel && a.lensMetadata.lensID == b.lensMetadata.lensID
            && a.lensMetadata.lensSpecification == b.lensMetadata.lensSpecification
            && a.lensMetadata.focalLength == b.lensMetadata.focalLength
    }

    /// Why Merge Brackets… cannot open; `nil` when it can.
    var mergeBracketsRefusal: String? {
        if let block = mergeBlock("merged") { return block }
        return merging.brackets.isEmpty ? "No brackets were found in this roll" : nil
    }

    /// Why `frame` cannot be separated; `nil` when it can.
    func separateRefusal(_ frame: Frame) -> String? {
        guard frame.isMerged else { return "Only a merged frame can be separated" }
        if let block = mergeBlock("separated") { return block }
        guard let roll, roll.frames.indices.contains(frame.id), roll.frames[frame.id].url == frame.url else { return "Only a merged frame can be separated" }
        return nil
    }

    func canSeparate(_ frame: Frame) -> Bool { separateRefusal(frame) == nil }

    /// Why Edit Merge… cannot open on `frame`; `nil` when it can.
    func editMergeRefusal(_ frame: Frame) -> String? {
        guard frame.isMerged else { return "Only a merged frame can be edited" }
        if let block = mergeBlock("merged") { return block }
        guard let roll, roll.frames.indices.contains(frame.id), roll.frames[frame.id].url == frame.url else { return "Only a merged frame can be edited" }
        return nil
    }

    func canEditMerge(_ frame: Frame) -> Bool { editMergeRefusal(frame) == nil }

    // MARK: Asking for a merge

    /// Merge Selected Frames… and a menu's Merge 3 Frames…: the merge dialog on `frames`.
    func beginMerge(_ frames: [Frame]) {
        guard canMerge(frames) else { return }
        merging.session = .frames(frames.map(\.url))
    }

    /// Merge Brackets…, on the Roll menu, the sheet's ground and the notice: the merge dialog on every bracket found.
    func beginMergeBrackets() {
        guard mergeBracketsRefusal == nil else { return }
        merging.session = .brackets(merging.brackets)
    }

    /// Edit Merge…: the merge dialog on the merged frame `frame`.
    func beginEditMerge(_ frame: Frame) {
        guard canEditMerge(frame) else { return }
        merging.session = .edit(frame.url)
    }

    /// The merge dialog is closed, whatever it came to.
    func endMerge() {
        merging.session = nil
    }

    // MARK: The menu bar's facts

    /// What the menu bar needs of merging, for the frames selected or open now.
    func mergeFacts() -> MergeFacts {
        let frames = selectedFrames
        var facts = MergeFacts()
        if frames.count > 1 {
            facts.mergeSelectionHelp = mergeRefusal(frames)
            facts.canMergeSelection = facts.mergeSelectionHelp == nil
        } else {
            facts.mergeSelectionHelp = mergeBlock("merged") ?? "Select frames of one scene at different exposures to merge them"
        }
        facts.mergeBracketsHelp = mergeBracketsRefusal
        facts.canMergeBrackets = facts.mergeBracketsHelp == nil
        if frames.count == 1, let frame = frames.first, frame.isMerged {
            facts.isMergedSelected = true
            facts.canEditMerge = canEditMerge(frame)
            facts.canSeparate = canSeparate(frame)
            facts.mergedHelp = separateRefusal(frame)
        } else {
            facts.mergedHelp = "Select a merged frame"
        }
        return facts
    }

    /// Notes the facts at once, as a change of the roll does, so a key that follows reads them current.
    func noteMergeFacts() {
        let now = mergeFacts()
        if now != merging.facts { merging.facts = now }
    }

    /// Notes the facts, and again a turn after anything they read changes, as `followSelectionFlag` does. Started once,
    /// as the model is made.
    func followMergeFacts() {
        let now = withObservationTracking { mergeFacts() } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.followMergeFacts() }
        }
        if now != merging.facts { merging.facts = now }
    }

    // MARK: Frames arriving

    /// Frames arriving in the roll on screen in place of those at `leaving` (the synchronous `replaceFrames` beside
    /// `dropFrames`): `frames` read away from the main actor, then put in, their edits read into the session, the frames
    /// not yet measured measured, and the library's count and covers of the roll brought up to date. Returns the frames
    /// that arrived, numbered; none when another roll opened meanwhile.
    @discardableResult
    func replaceFrames(_ leaving: Set<URL>, with frames: [Frame], selecting chosen: URL? = nil) async -> [Frame] {
        guard let folder = roll?.folder else { return [] }
        let library = recipeLibrary
        let arrivals = await Task.detached(priority: .userInitiated) { FrameArrivals.read(frames, library: library) }.value
        guard roll?.folder == folder else { return [] }
        let arrived = replaceFrames(leaving, with: arrivals, selecting: chosen)
        restoreArrivals(arrived)
        if !arrived.isEmpty, !isDeveloping { analyzeRoll() }
        noteFramesReplaced()
        return arrived
    }

    /// Reads the arrivals' saved recipes into the session, as a roll's restore reads every frame's
    /// (`restoreManualSession`), but for these frames alone: the roll's own stock and choices stay as they are, since a few
    /// frames' recipes do not speak for the roll. Their own Rated at and Lab balance and their measurements follow.
    private func restoreArrivals(_ frames: [Frame]) {
        guard !frames.isEmpty else { return }
        let generation = manualGeneration, previous = merging.arrivalRestore
        seedAgentFrameChanges(for: frames)
        merging.arrivalRestore = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            var read: [(Frame, RecipeStore.Checked?)] = []
            for frame in frames {
                guard generation == manualGeneration else { return }
                // A frame gone again meanwhile is not read into the session.
                guard let current = roll?.frames.first(where: { $0.url == frame.url }) else { continue }
                switch await loadManualRecipe(for: current, generation: generation) {
                case .superseded: return
                case .loaded(let checked): read.append((current, checked))
                case .unread: read.append((current, nil))
                }
            }
            guard generation == manualGeneration, !read.isEmpty else { return }
            let present = read.filter { pair in roll?.frames.contains { $0.url == pair.0.url } == true }
            restoreFrameLooks(for: present.map(\.0), checked: present.map(\.1))
            let latest = RestoredRoll(frames: present.map(\.0), checked: present.map(\.1))
            for (frame, _) in present {
                guard let analysis = latest.analyses[frame.url], let source = latest.sources[frame.url] else { continue }
                films?.seedAnalysis(analysis, for: frame, source: source)
                recordRestored(FrameMeasurement(analysis: analysis, source: source), for: frame)
            }
            for (frame, _) in present { recordAgentFrameChange(for: frame) }
        }
    }

    /// The open roll has other frames: the library's count of it follows, and its covers are read again.
    private func noteFramesReplaced() {
        guard let roll, let entry = bookmarks.roll(atPath: roll.folder.path),
              bookmarks.updateRoll(id: entry.id, { $0.count(raws: roll.rawCount, shown: roll.frames.count) }) != nil else { return }
        library = bookmarks.rolls
        invalidateLibraryCovers(entry.id)
        noteInLibrary(roll)
    }

    // MARK: Separate Frames

    /// Separate Frames: the merged frame's document and its own recipe go to the Trash, where Finder's Put Back returns
    /// them, and its members are frames of their own again, each where it was taken, with what they had before the merge.
    /// No RAW file is moved or written. As frames leave the roll (RollModel+Frames): the frame view gives way to the sheet,
    /// a press or a gesture open ends as its own step and every save under way lands first, a save that cannot be made
    /// stops it before anything has gone, and while it runs no frame opens, no flag changes and nothing is pasted. The
    /// selection goes to the base, and the frame view comes back on it if it was open.
    func separateFrames(_ frame: Frame) {
        guard canSeparate(frame), let folder = roll?.folder, let merge = frame.merge else { return }
        let wasOpen = isFrameOpen
        if isFrameOpen { closeFrame() }
        let members = merge.members.map { Frame(id: 0, url: $0.url, info: $0.info) }
        let base = merge.base.url, name = frame.name, separate = merging.separateFile
        let line = "Separating \(name)…", paste = pasteTask, notice = ClipboardNotice(kind: .working, text: line)
        frameMove = line
        paste?.cancel()
        showClipboardNotice(notice)
        frameMoveTask = Task { [weak self] in
            guard let self else { return }
            defer {
                frameMove = nil
                frameMoveTask = nil
                movingFrames = []
            }
            _ = await paste?.value
            if clipboardNotice != notice { showClipboardNotice(notice) }
            do {
                try await flushManualSaves()
            } catch {
                showClipboardNotice(ClipboardNotice(kind: .failed,
                    text: "\(name) stays merged: its adjustments could not be saved (\(error.localizedDescription))"))
                return
            }
            guard roll?.folder == folder, !isDeveloping, !isScanning else {
                dismissClipboardNotice()
                return
            }
            guard !maskSeedUnsaved.contains(frame.url) else {
                showClipboardNotice(ClipboardNotice(kind: .failed,
                    text: "\(name) stays merged because a missing mask seed or removal patch prevents saving its adjustments"))
                return
            }
            movingFrames = [frame.url]
            let outcome = await Task.detached(priority: .userInitiated) { separate(frame.url) }.value
            guard outcome.isMoved else {
                if case .failed(let why) = outcome {
                    showClipboardNotice(ClipboardNotice(kind: .failed, text: "\(name) stays merged: \(why)"))
                } else {
                    showClipboardNotice(ClipboardNotice(kind: .failed, text: "\(name) stays merged"))
                }
                return
            }
            // Another roll opened meanwhile: the document went to the Trash, and this roll is not on screen to change.
            guard roll?.folder == folder else { return }
            let arrived = await replaceFrames([frame.url], with: members, selecting: base)
            declineBrackets(among: Set(arrived.map(\.url)))
            await refreshBrokenMerges(claimedBy: frame.url)
            Self.mergeLog.info("separated \(name, privacy: .public) into \(arrived.count) frames")
            showClipboardNotice(Self.separatedNotice(name: name, count: members.count, outcome: outcome))
            if wasOpen, roll?.folder == folder, selectedFrame?.url == base {
                frameMove = nil
                openFrame()
            }
        }
    }

    /// After a Separate: a merge document the roll could not show only because the frame separated claimed a raw of it
    /// (`BrokenMerge.Problem.claimed`) is read again as a fresh open reads it. One whose members are all there now is a
    /// merged frame in their place, and the roll's broken merges are those a fresh open would find. The folder is read
    /// again only then, so a Separate in a roll with no such document reads nothing.
    func refreshBrokenMerges(claimedBy document: URL) async {
        guard let roll, roll.brokenMerges.contains(where: { broken in
            if case .claimed(let owner) = broken.problem { return owner.lastPathComponent == document.lastPathComponent }
            return false
        }) else { return }
        let folder = roll.folder
        let scanned = await Task.detached(priority: .userInitiated) { await RollScanner.scan(folder) }.value
        guard let current = self.roll, current.folder == folder else { return }
        let present = Dictionary(current.frames.map { ($0.url.lastPathComponent, $0.url) }, uniquingKeysWith: { first, _ in first })
        let mergedNow = scanned.frames.filter { $0.isMerged && present[$0.url.lastPathComponent] == nil }
        let leaving = Set(mergedNow.flatMap(\.rawURLs).compactMap { present[$0.lastPathComponent] })
        replaceBrokenMerges(scanned.brokenMerges)
        guard !mergedNow.isEmpty else { return }
        await replaceFrames(leaving, with: mergedNow, selecting: selectedFrame?.url)
        Self.mergeLog.info("\(mergedNow.map(\.name).joined(separator: ", "), privacy: .public) shown again after a Separate")
    }

    /// "DSC04101-merged separated into 3 frames", and the files left behind, as a move tells them.
    static func separatedNotice(name: String, count: Int, outcome: FrameFiles.Outcome) -> ClipboardNotice {
        let text = "\(name) separated into \(framesText(count))"
        let failures = outcome.failures
        guard !failures.isEmpty else { return ClipboardNotice(kind: .done(symbol: "rectangle.stack"), text: text) }
        let entries = failures.map {
            ClipboardNotice.Detail(title: $0.file.lastPathComponent,
                                   secondaryLines: ["Still in \(DevelopStatusText.abbreviated($0.file.deletingLastPathComponent()))", $0.message])
        }
        return ClipboardNotice(kind: .done(symbol: "exclamationmark.triangle"), text: text + " · companions stayed behind",
                               detailEntries: entries, detailsHeading: "Companions left behind")
    }

    // MARK: The roll's notices

    /// "3 brackets in this roll", and how many frames they hold, while the roll's sheet is up and a bracket is found that its
    /// notice was not answered Not now for (docs/bracket-merge-plan.md, 4.1). Not while a merge is open.
    var bracketNotice: (line: String, frames: String)? {
        guard workspacePage == .roll, !isFrameOpen, merging.session == nil, let declined = merging.declined else { return nil }
        let brackets = merging.brackets
        guard brackets.contains(where: { !declined.contains($0.names) }) else { return nil }
        let line = brackets.count == 1 ? "1 bracket in this roll" : "\(brackets.count) brackets in this roll"
        return (line, Self.framesText(brackets.reduce(0) { $0 + $1.count }))
    }

    /// Not now on the notice: the brackets found now are not offered again for this roll, at this launch or the next.
    func declineBrackets() {
        declineBrackets(among: nil)
    }

    /// The brackets found among `urls`, or all of them, are answered Not now, and kept.
    private func declineBrackets(among urls: Set<URL>?) {
        guard let folder = roll?.folder else { return }
        let names = merging.brackets.filter { bracket in urls.map { bracket.frames.allSatisfy($0.contains) } ?? true }.map(\.names)
        guard !names.isEmpty else { return }
        let declined = (merging.declined ?? []).union(names)
        merging.declined = declined
        let store = BracketOfferStore(library: recipeLibrary), previous = merging.declinedRead
        merging.declinedRead = Task.detached(priority: .utility) {
            await previous?.value
            do {
                try store.save(declined, for: folder)
            } catch {
                Self.mergeLog.error("brackets' answer not kept: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// The roll's merged frames that could not be shown, each told once until its notice is closed (`Roll.brokenMerges`).
    var brokenMergeNotices: [BrokenMerge] {
        (roll?.brokenMerges ?? []).filter { !merging.dismissedBroken.contains(Self.brokenMergeKey($0)) }
    }

    /// Closes the notice of `broken` for this session.
    func dismissBrokenMerge(_ broken: BrokenMerge) {
        merging.dismissedBroken.insert(Self.brokenMergeKey(broken))
    }

    nonisolated static func brokenMergeKey(_ broken: BrokenMerge) -> String {
        broken.document.path + "\n" + (broken.member ?? "")
    }

    /// What a broken merge's Details says: what is wrong, what the roll shows meanwhile, and what brings it back.
    static func brokenMergeDetails(_ broken: BrokenMerge) -> [String] {
        let document = broken.document.lastPathComponent
        let place = DevelopStatusText.abbreviated(broken.document.deletingLastPathComponent())
        let meanwhile = "Until then its frames show as frames of their own. No RAW file was changed."
        switch broken.problem {
        case .missing:
            return ["\(broken.member ?? "A RAW file") is not beside \(document) in \(place).",
                    "Put it back there and open the roll again to see \(broken.name).", meanwhile]
        case .changed:
            return ["\(broken.member ?? "A RAW file") is not the file that was merged: it has been written again since.",
                    "Merge the frames again to make \(broken.name) from it as it is now.", meanwhile]
        case .claimed(let other):
            return ["\(broken.member ?? "A RAW file") is in \(other.deletingPathExtension().lastPathComponent) already, and a RAW file can be in one merged frame.",
                    "Separate that frame to see \(broken.name).", meanwhile]
        case .unreadable(.newerVersion):
            return ["\(document) in \(place) was made by a newer version of Argent, which can show it.", meanwhile]
        case .unreadable(let failure):
            return ["\(document) in \(place) could not be read: \(failure.localizedDescription).", meanwhile]
        }
    }

    // MARK: Words

    /// A member's exposure over the base's, as the menus say it: "0 EV", "−2 EV", "+1.3 EV".
    static func stopsText(_ stops: Double) -> String {
        let tenths = (stops * 10).rounded() / 10
        if tenths == 0 { return "0 EV" }
        let magnitude = abs(tenths)
        let number = magnitude == magnitude.rounded() ? String(Int(magnitude)) : String(format: "%.1f", magnitude)
        return (tenths < 0 ? "\u{2212}" : "+") + number + " EV"
    }

    /// The merged frame's members as the Adjust line's menu lists them: each by name, its exposure over the base's and its
    /// shutter time, the base marked, a tick on each the merge takes in.
    static func memberRows(of merge: Frame.Merge) -> [(id: String, title: String, isIncluded: Bool)] {
        zip(merge.document.members.indices, merge.members).map { index, member in
            let recorded = merge.document.members[index]
            var parts = [member.url.deletingPathExtension().lastPathComponent, stopsText(recorded.exposureStops)]
            if let shutter = member.info.exposureTime.flatMap(RollHeading.shutter) { parts.append(shutter) }
            if index == merge.document.base { parts.append("Base") }
            return ("merge.member.\(index)", parts.joined(separator: " · "), recorded.isIncluded)
        }
    }
}

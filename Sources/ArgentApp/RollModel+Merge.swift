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
    var editMergeHelp: String?
    var canSeparate = false
    var separateHelp: String?
    var mergedHelp: String? { separateHelp }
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
    /// The merge dialog, while a merge is asked for (`MergeDialog`).
    var dialog: MergeDialog?
    /// Makes the dialog's planner with the roll's decoder choices; tests give their own digests.
    @ObservationIgnored var makePlanner: @Sendable (DecoderChoices) throws -> MergePlanner = { try MergePlanner(decoderChoices: $0) }
    /// Writes a plan, as `MergeWriter.write` does; tests override this to inject failures or stops.
    @ObservationIgnored var write: (@Sendable (MergePlanner.Plan, URL) async throws -> MergeWriter.Written)? = nil
    /// A merge being written, which its notice's close stops before it writes.
    @ObservationIgnored var act: MergeStop?
    /// What the notice on screen offers beyond the clipboard notice's own buttons (`MergeNoticeOffer`).
    var offer: MergeNoticeOffer?
    /// Each merged frame just made, the base's film as the sheet showed it at each cell size: its cell shows it until its own
    /// film crossfades over it (`FrameCell`, docs/bracket-merge-plan.md, 4.3).
    @ObservationIgnored var arriving: [URL: [Int: CGImage]] = [:]
    /// Frames that arrived in a settled roll and wait for their measurements to be admitted into its decision, rather than
    /// the roll balanced again (`RollModel.admitArrivals`).
    @ObservationIgnored var admissions: Set<URL> = []
}

/// What a merge's notice offers beyond the clipboard notice's own buttons: Separate for the frame it made, and a close that
/// stops the merge while it is being written. Kept for the one notice it was shown with (`notice`).
struct MergeNoticeOffer: Equatable {
    var notice: ClipboardNotice
    /// The merged frame Separate separates.
    var separates: URL?
    /// The notice's close stops the merge (`RollModel.stopMerging`).
    var stopsMerge = false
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
        let store = BracketOfferStore(library: recipeLibrary), previous = merging.declinedRead
        merging.declinedRead = Task { [weak self] in
            await previous?.value
            let declined = await Task.detached(priority: .utility) { store.declined(for: folder) }.value
            guard let self, roll?.folder == folder else { return }
            merging.declined = declined.union(merging.declined ?? [])
        }
    }

    // MARK: Whether frames can be merged

    /// Why no merge or separation can change the roll's frames now, whatever they are; `nil` while one can. What
    /// `canChangeFrames` refuses, but in the frame view too, where Edit Merge… and Separate Frames are offered; and while
    /// a merge is open. `done` is the verb the line ends in: "merged", "separated".
    func mergeBlock(_ done: String) -> String? {
        if let block = mergeWorkBlock(done) { return block }
        if merging.session != nil { return "A merge is open" }
        return nil
    }

    /// Why a merge cannot be written to the roll now: `mergeBlock`, but for the merge the dialog has open, whose Merge asks.
    func mergeWorkBlock(_ done: String) -> String? {
        guard roll != nil else { return "Open a roll to work with its frames" }
        if !rollAllowsChangingFrames { return "Argent never changes a card: import its frames into a roll first" }
        if importHoldsFrames { return "Frames can be \(done) when the import is done" }
        if isDeveloping { return "Frames can be \(done) when the develop is done" }
        if frameMove != nil { return "Frames are being moved" }
        if isScanning || isRestoringManual || isQuitting { return "Frames can be \(done) once the roll has opened" }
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
        openMergeDialog(.frames(frames.map(\.url)))
    }

    /// Merge Brackets…, on the Roll menu, the sheet's ground and the notice: the merge dialog on every bracket found.
    func beginMergeBrackets() {
        guard mergeBracketsRefusal == nil else { return }
        merging.session = .brackets(merging.brackets)
        openMergeDialog(.brackets(merging.brackets))
    }

    /// Edit Merge…: the merge dialog on the merged frame `frame`.
    func beginEditMerge(_ frame: Frame) {
        guard canEditMerge(frame) else { return }
        merging.session = .edit(frame.url)
        openMergeDialog(.edit(frame.url))
    }

    /// The merge dialog is closed, whatever it came to: Cancel, Escape, a click beside it, or Merge, which has taken its
    /// plans. The planner stops where it is and lets its decodes go; nothing has been written.
    func endMerge() {
        guard merging.dialog != nil || merging.session != nil else { return }
        merging.dialog?.close()
        merging.dialog = nil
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
            facts.editMergeHelp = editMergeRefusal(frame)
            facts.canEditMerge = facts.editMergeHelp == nil
            facts.separateHelp = separateRefusal(frame)
            facts.canSeparate = facts.separateHelp == nil
        } else {
            facts.editMergeHelp = "Select a merged frame"
            facts.separateHelp = "Select a merged frame"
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

    // MARK: Merging

    /// Why the dialog's Merge, Merge 3 or Done cannot act now, for its help tag; `nil` when it can.
    var mergeConfirmRefusal: String? {
        guard let dialog = merging.dialog else { return "No merge is open" }
        if let block = mergeWorkBlock("merged") { return block }
        guard roll?.folder == dialog.rollFolder else { return "Open a roll to work with its frames" }
        switch dialog.kind {
        case .brackets:
            if dialog.openRow != nil { return nil }
            if !dialog.isPlanned { return "The brackets are still being lined up" }
            return dialog.tickedRows.isEmpty ? "Tick the brackets to merge" : nil
        case .frames, .edit:
            guard let row = dialog.shownRow else { return "No merge is open" }
            if let refusal = row.refusal { return refusal }
            return row.canMerge ? nil : "The frames are still being lined up"
        }
    }

    /// The dialog's Merge, and Return: the merge written, the members leaving the roll and the merged frame arriving in
    /// their place. Merge Brackets…'s Merge 3 does so for each bracket ticked; on a bracket opened from its list, Done goes
    /// back to the list. Edit Merge's Done makes the merged frame again, in place, keeping its recipe; with nothing changed
    /// it writes nothing.
    func confirmMerge() {
        guard let dialog = merging.dialog, mergeConfirmRefusal == nil, roll?.folder == dialog.rollFolder else { return }
        switch dialog.kind {
        case .frames:
            guard let plan = dialog.shownRow?.plan else { return }
            endMerge()
            performMerges([plan], several: false)
        case .brackets:
            if dialog.openRow != nil {
                closeMergeRow()
                return
            }
            let plans = dialog.tickedRows.compactMap(\.plan)
            // A bracket seen in the list and left unticked, by the photographer or because it should not be merged, has had
            // its answer: the roll's notice does not offer it again, as after Not now. Merge Brackets… still lists it.
            let left = Set(dialog.rows.filter { !($0.isTicked && $0.canMerge) }.flatMap { $0.frames.map(\.url) })
            endMerge()
            if !left.isEmpty { declineBrackets(among: left) }
            performMerges(plans, several: true)
        case .edit(let merged):
            guard let plan = dialog.shownRow?.plan else { return }
            endMerge()
            // Nothing changed, the same base and the same frames taken in: nothing written, though a plan made again measures
            // the exposures again, to the last digit perhaps not as before.
            guard let old = merged.merge?.document, !Self.sameMerge(plan.document, old) else { return }
            performMerges([plan], several: false, editing: merged)
        }
    }

    /// Whether two documents merge the same frames on the same base, by name.
    nonisolated static func sameMerge(_ a: MergeDocument, _ b: MergeDocument) -> Bool {
        func included(_ document: MergeDocument) -> Set<String> { Set(document.members.filter(\.isIncluded).map(\.fileName)) }
        return a.members[safe: a.base]?.fileName == b.members[safe: b.base]?.fileName && included(a) == included(b)
            && Set(a.members.map(\.fileName)) == Set(b.members.map(\.fileName))
    }

    /// Edit Merge's Separate Frames, at the footer's leading end: the dialog closes and the merged frame is separated.
    func separateFromMergeDialog() {
        guard separateFromMergeDialogRefusal == nil, let merged = merging.dialog?.editing,
              let frame = roll?.frames.first(where: { $0.url == merged.url }) else { return }
        endMerge()
        separateFrames(frame)
    }

    /// Why Edit Merge's Separate Frames cannot act, for its help tag: `separateRefusal`, but for the merge the dialog has
    /// open, which it closes.
    var separateFromMergeDialogRefusal: String? {
        guard let merged = merging.dialog?.editing, roll?.frames.contains(where: { $0.url == merged.url }) == true else {
            return "Only a merged frame can be separated"
        }
        return mergeWorkBlock("separated")
    }

    /// Writes `plans`, each its merge document and its merged frame's recipe from its base's (`MergeWriter`), and brings the
    /// merged frames into the roll in place of their members (`replaceFrames`), the selection on the first. As frames
    /// leaving the roll are (RollModel+Frames): the frame view gives way to the sheet and comes back on the merged frame,
    /// every save under way lands first so each base's recipe is written as it stands, and meanwhile no frame opens, no
    /// flag changes and nothing is pasted. Its notice's close stops it between merges. A merge that fails is named, and
    /// leaves the folder and the roll as they were; with several, those before and after it are still made. No RAW file is
    /// written, moved or renamed.
    private func performMerges(_ plans: [MergePlanner.Plan], several: Bool, editing: Frame? = nil) {
        guard !plans.isEmpty, let folder = roll?.folder, mergeWorkBlock("merged") == nil else { return }
        let root = folder.canonicalPath
        let prefix = root == "/" ? "/" : root + "/"
        guard plans.allSatisfy({
            let parent = $0.documentURL.deletingLastPathComponent().canonicalPath
            return parent == root || parent.hasPrefix(prefix)
        }) else { return }
        let wasOpen = isFrameOpen
        if isFrameOpen { closeFrame() }
        let stop = MergeStop()
        merging.act = stop
        let line = several && plans.count > 1 ? "Merging brackets… 1 of \(plans.count)"
            : "Merging \(Self.framesText(plans[0].document.members.filter(\.isIncluded).count))…"
        let paste = pasteTask, write = merging.write, library = recipeLibrary
        let editedStock = editing.flatMap { films?.stocks[safe: stockIndex(for: $0)] }
        frameMove = line
        paste?.cancel()
        showMergeNotice(ClipboardNotice(kind: .working, text: line), stopsMerge: true)
        let framesBefore = roll?.frames.count ?? 0
        frameMoveTask = Task { [weak self] in
            guard let self else { return }
            defer {
                frameMove = nil
                frameMoveTask = nil
                if merging.act === stop { merging.act = nil }
            }
            _ = await paste?.value
            do {
                try await flushManualSaves()
            } catch {
                showMergeNotice(ClipboardNotice(kind: .failed, text: "Nothing was merged: the frames’ adjustments could not be saved (\(error.localizedDescription))"))
                return
            }
            guard !stop.isStopped else { return }
            guard roll?.folder == folder, !isDeveloping, !isScanning else {
                dismissClipboardNotice()
                return
            }
            var made: [(plan: MergePlanner.Plan, written: MergeWriter.Written, flagged: Bool)] = []
            var failures: [(name: String, why: String)] = []
            for (index, plan) in plans.enumerated() {
                guard !stop.isStopped else { break }
                if several, index > 0 {
                    showMergeNotice(ClipboardNotice(kind: .working, text: "Merging brackets… \(index + 1) of \(plans.count)"), stopsMerge: true)
                }
                // A missing mask seed or removal patch holds back a frame's save without making flushManualSaves throw.
                // Refuse any plan that would replace such a frame so its unsaved session edits are never discarded.
                let replaced = editing.map { [$0.url] } ?? plan.members.map(\.url)
                if let blocked = replaced.first(where: { maskSeedUnsaved.contains($0) }) {
                    let blockedName = blocked.deletingPathExtension().lastPathComponent
                    let why = "a missing mask seed or removal patch prevents saving \(blockedName)’s adjustments"
                    Self.mergeLog.error("\(plan.frame.name, privacy: .public) not merged: \(why, privacy: .public)")
                    failures.append((plan.frame.name, why))
                    continue
                }
                // The base's flag goes to a new merged frame (docs/bracket-merge-plan.md, 3.2); Edit Merge keeps the frame's.
                let flagged = editing.map(isFlagged)
                    ?? roll?.frames.first { $0.url.lastPathComponent == plan.frame.baseURL.lastPathComponent }.map(isFlagged) ?? false
                let started = ContinuousClock.now
                do {
                    let written: MergeWriter.Written
                    if let write {
                        written = try await write(plan, library)
                    } else {
                        written = try await MergeWriter.write(plan, stock: editedStock, library: library)
                    }
                    Self.mergeLog.info("wrote \(plan.frame.name, privacy: .public) in \(ContinuousClock.now - started, privacy: .public)")
                    made.append((plan, written, flagged))
                } catch {
                    Self.mergeLog.error("\(plan.frame.name, privacy: .public) not merged: \(error.localizedDescription, privacy: .public)")
                    failures.append((plan.frame.name, Self.mergeLine(error)))
                }
            }
            // Another roll opened meanwhile: what was written is in its folder, and this roll is not on screen to change.
            guard roll?.folder == folder else { return }
            guard !made.isEmpty else {
                if let failure = failures.first {
                    let verb = editing == nil ? "was not merged" : "was not changed"
                    showMergeNotice(ClipboardNotice(kind: .failed, text: "\(failure.name) \(verb): \(failure.why)",
                                                    details: failures.dropFirst().map { "\($0.name): \($0.why)" }))
                } else {
                    dismissClipboardNotice()
                }
                return
            }
            seedArrivingPictures(for: made.map(\.plan))
            let leaving = Set(made.flatMap { item in item.plan.editing.map { [$0.url] } ?? item.plan.members.map(\.url) })
            let arrivals = made.map(\.written.frame)
            let editedEntry = editing.flatMap { flagged[$0.url] }
            let arrived = await replaceFrames(leaving, with: arrivals, selecting: arrivals.first?.url)
            for item in made where item.flagged {
                guard let frame = roll?.frames.first(where: { $0.url == item.written.frame.url }), !isFlagged(frame),
                      let identity = flagIdentity(frame) else { continue }
                if let editedEntry { otherFlags.removeAll { $0 == editedEntry } }
                // Written as the merge's own, not through `setFlag`: no flag changes by hand while frames move
                // (`canChangeFlags`), which refused this one too, and it is no step of Edit > Undo, as the merge is none.
                writeFlags([FrameFlagUpdate(frame: frame, identity: identity, isOn: true)])
            }
            Self.mergeLog.info("merged \(made.count) of \(plans.count): \(arrived.map(\.name).joined(separator: ", "), privacy: .public)")
            showMergeNotice(Self.mergedNotice(made.map(\.plan), framesBefore: framesBefore, framesAfter: roll?.frames.count ?? 0,
                                              several: several, editing: editing, failures: failures),
                            separates: several || editing != nil ? nil : arrivals.first?.url)
            if wasOpen, let first = arrivals.first, roll?.folder == folder, selectedFrame?.url == first.url {
                frameMove = nil
                openFrame()
            }
        }
    }

    /// The close of "Merging 3 frames…": the merge stops before it writes, or between brackets, and its line goes.
    func stopMerging() {
        merging.act?.stop()
        dismissClipboardNotice()
    }

    /// What a merge came to (docs/bracket-merge-plan.md, 4.4): "3 frames merged into DSC04101-merged", or the line of a
    /// member the planner left out; "3 brackets merged · 24 frames are now 16" with each in Details; Edit Merge's frame made
    /// again from its frames now; and the failures among several, named in Details.
    static func mergedNotice(_ plans: [MergePlanner.Plan], framesBefore: Int, framesAfter: Int, several: Bool, editing: Frame?,
                             failures: [(name: String, why: String)]) -> ClipboardNotice {
        let symbol = "rectangle.stack"
        if let editing, let plan = plans.first {
            let count = plan.document.members.filter(\.isIncluded).count
            return ClipboardNotice(kind: .done(symbol: symbol), text: "\(editing.name) is now made from \(framesText(count))")
        }
        if !several, let plan = plans.first {
            let count = plan.document.members.filter(\.isIncluded).count
            let done = "\(framesText(count)) merged into \(plan.frame.name)"
            guard let first = plan.leftOut.first else { return ClipboardNotice(kind: .done(symbol: symbol), text: done) }
            return ClipboardNotice(kind: .done(symbol: "exclamationmark.triangle"), text: first.line,
                                   details: [done] + plan.leftOut.dropFirst().map(\.line), detailsHeading: plan.frame.name,
                                   detailsHint: "What was merged, and what was left out")
        }
        let brackets = plans.count == 1 ? "1 bracket merged" : "\(plans.count) brackets merged"
        let entries = plans.map { plan in
            let members = plan.members.map(\.name)
            let range = members.count > 1 ? "\(members[0]) to \(members[members.count - 1])" : members.first ?? ""
            let count = plan.document.members.filter(\.isIncluded).count
            return ClipboardNotice.Detail(title: plan.frame.name, secondaryLines: ["\(framesText(count)) merged, \(range)"] + plan.leftOut.map(\.line))
        } + failures.map { ClipboardNotice.Detail(title: "\($0.name) was not merged", secondaryLines: [$0.why]) }
        return ClipboardNotice(kind: .done(symbol: failures.isEmpty ? symbol : "exclamationmark.triangle"),
                               text: "\(brackets) · \(framesBefore) frames are now \(framesAfter)",
                               detailEntries: entries, detailsHeading: failures.isEmpty ? "Merged frames" : "Merged frames, and those that were not",
                               detailsHint: "Each merged frame, and the frames it was made from")
    }

    /// Shows `notice` with what a merge's notice offers beyond the clipboard notice's own: Separate, or a close that stops the
    /// merge. A notice with Separate or Details stays as long as one with Undo, the clipboard notice's 6 seconds.
    func showMergeNotice(_ notice: ClipboardNotice, separates: URL? = nil, stopsMerge: Bool = false) {
        merging.offer = separates == nil && !stopsMerge ? nil : MergeNoticeOffer(notice: notice, separates: separates, stopsMerge: stopsMerge)
        showClipboardNotice(notice, for: separates == nil ? nil : .seconds(6))
    }

    /// What the notice on screen offers beyond its own buttons, if it is the merge's notice that offers it.
    var mergeNoticeOffer: MergeNoticeOffer? {
        guard let offer = merging.offer, offer.notice == clipboardNotice else { return nil }
        return offer
    }

    /// The notice's Separate: the frame just merged is separated again.
    func separateFromNotice() {
        guard let url = mergeNoticeOffer?.separates, let frame = roll?.frames.first(where: { $0.url == url }) else { return }
        dismissClipboardNotice()
        separateFrames(frame)
    }

    /// The base's film as the sheet shows it, at each cell size it has been made at, for the merged frame's cell to show
    /// until its own film crossfades over it.
    private func seedArrivingPictures(for plans: [MergePlanner.Plan]) {
        guard let films, let roll else { return }
        for plan in plans {
            guard let base = roll.frames.first(where: { $0.url.lastPathComponent == plan.frame.baseURL.lastPathComponent }) else { continue }
            let stock = stockIndex(for: base), settings = settings(for: base, stock: stock)
            var pictures: [Int: CGImage] = [:]
            for size in cellPixelSizes {
                if let image = films.cachedFilm(base, stock: stock, settings: settings, space: output.space, maxPixelSize: size) {
                    pictures[size] = image
                }
            }
            if !pictures.isEmpty { merging.arriving[plan.frame.url] = pictures }
        }
    }

    /// The picture a merged frame's cell shows as it arrives, at `pixelSize`: its base's film as the sheet showed it.
    func arrivingPicture(for frame: Frame, pixelSize: Int) -> CGImage? {
        guard frame.isMerged, let pictures = merging.arriving[frame.url] else { return nil }
        return pictures[pixelSize] ?? pictures.max { $0.key < $1.key }?.value
    }

    /// The merged frame's own film is up: its arriving picture is no longer wanted.
    func forgetArrivingPicture(for frame: Frame) {
        merging.arriving[frame.url] = nil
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
        merging.declinedRead = Task { [weak self] in
            await previous?.value
            let combined: Set<[String]>? = await Task.detached(priority: .utility) {
                let combined = store.declined(for: folder).union(declined)
                do {
                    try store.save(combined, for: folder)
                    return combined
                } catch {
                    Self.mergeLog.error("brackets' answer not kept: \(error.localizedDescription, privacy: .public)")
                    return nil
                }
            }.value
            guard let self, let combined, roll?.folder == folder else { return }
            merging.declined = combined.union(merging.declined ?? [])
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

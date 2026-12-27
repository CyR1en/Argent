import AppKit
import ArgentCore
import ArgentRoll
import CryptoKit
import Foundation
import os

struct RollBracket: Sendable, Hashable {
    let frames: [URL]
    let base: URL
    let stops: [Double]

    var count: Int { frames.count }
    var names: [String] { frames.map(\.lastPathComponent) }
}

struct SheetBracketMark: Equatable {
    var leading = false
    var trailing = false
    var count = 0

    static let none = SheetBracketMark()
}

enum MergeSession: Equatable {
    case frames([URL])
    case brackets([RollBracket])
    case edit(URL)
}

struct MergeFacts: Equatable {
    var canMergeSelection = false
    var mergeSelectionHelp: String?
    var canMergeBrackets = false
    var mergeBracketsHelp: String?
    var isMergedSelected = false
    var canEditMerge = false
    var editMergeHelp: String?
    var canSeparate = false
    var separateHelp: String?
    var mergedHelp: String? { separateHelp }
}

struct FrameArrivals: Sendable {
    var frames: [Frame]
    var sources: [URL: SourceStamp] = [:]
    var seen: [URL: SourceStamp] = [:]
    var restored = RestoredRoll(frames: [], recipes: [])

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
            header.recordSources(in: &arrivals.seen)
        }
        arrivals.restored = RestoredRoll(frames: arrivals.frames,
                                         checked: RecipeStore.checked(for: arrivals.frames, library: library, check: .knownOnly))
        return arrivals
    }
}

@MainActor @Observable final class MergeState {
    fileprivate(set) var brackets: [RollBracket] = []
    fileprivate(set) var session: MergeSession?
    fileprivate(set) var declined: Set<[String]>?
    fileprivate(set) var dismissedBroken: Set<String> = []
    fileprivate(set) var facts = MergeFacts()

    @ObservationIgnored fileprivate var framesSeen: [Frame] = []
    @ObservationIgnored fileprivate var folderSeen: URL?
    @ObservationIgnored var declinedRead: Task<Void, Never>?
    @ObservationIgnored var arrivalRestore: Task<Void, Never>?
    @ObservationIgnored var separateFile: @Sendable (URL) -> FrameFiles.Outcome = { FrameFiles.separate($0) }
    var dialog: MergeDialog?
    @ObservationIgnored var makePlanner: @Sendable (DecoderChoices) throws -> MergePlanner = { try MergePlanner(decoderChoices: $0) }
    @ObservationIgnored var write: (@Sendable (MergePlanner.Plan, URL) async throws -> MergeWriter.Written)? = nil
    @ObservationIgnored var act: MergeStop?
    var offer: MergeNoticeOffer?
    @ObservationIgnored var arriving: [URL: [Int: CGImage]] = [:]
    @ObservationIgnored var admissions: Set<URL> = []
}

struct MergeNoticeOffer: Equatable {
    var notice: ClipboardNotice
    var separates: URL?
    var stopsMerge = false
}

struct BracketOfferStore: Sendable {
    static let format = "camera.argent.bracket-offers"

    struct Record: Codable, Equatable {
        var format = BracketOfferStore.format
        var version = 1
        var declined: [[String]]
    }

    let library: URL

    var folder: URL { library.appendingPathComponent("Bracket Offers/v1", isDirectory: true) }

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

enum MergeKeys {
    static let merge = KeyChord("m", [.shift, .command])
}

extension RollModel {
    nonisolated private static let mergeLog = Logger(subsystem: "camera.argent.Argent", category: "merge")

    var mergeSession: MergeSession? { merging.session }

    var rollBrackets: [RollBracket] { merging.brackets }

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

    func mergeBlock(_ done: String) -> String? {
        if let block = mergeWorkBlock(done) { return block }
        if merging.session != nil { return "A merge is open" }
        return nil
    }

    func mergeWorkBlock(_ done: String) -> String? {
        guard roll != nil else { return "Open a roll to work with its frames" }
        if !rollAllowsChangingFrames { return "Argent never changes a card: import its frames into a roll first" }
        if importHoldsFrames { return "Frames can be \(done) when the import is done" }
        if isDeveloping { return "Frames can be \(done) when the develop is done" }
        if frameMove != nil { return "Frames are being moved" }
        if isScanning || isRestoringManual || isQuitting { return "Frames can be \(done) once the roll has opened" }
        return nil
    }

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

    private static func sameSetup(_ a: ARWFrameInfo, _ b: ARWFrameInfo) -> Bool {
        a.model == b.model && a.lensMetadata.lensModel == b.lensMetadata.lensModel && a.lensMetadata.lensID == b.lensMetadata.lensID
            && a.lensMetadata.lensSpecification == b.lensMetadata.lensSpecification
            && a.lensMetadata.focalLength == b.lensMetadata.focalLength
    }

    var mergeBracketsRefusal: String? {
        if let block = mergeBlock("merged") { return block }
        return merging.brackets.isEmpty ? "No brackets were found in this roll" : nil
    }

    func separateRefusal(_ frame: Frame) -> String? {
        guard frame.isMerged else { return "Only a merged frame can be separated" }
        if let block = mergeBlock("separated") { return block }
        guard let roll, roll.frames.indices.contains(frame.id), roll.frames[frame.id].url == frame.url else { return "Only a merged frame can be separated" }
        return nil
    }

    func canSeparate(_ frame: Frame) -> Bool { separateRefusal(frame) == nil }

    func editMergeRefusal(_ frame: Frame) -> String? {
        guard frame.isMerged else { return "Only a merged frame can be edited" }
        if let block = mergeBlock("merged") { return block }
        guard let roll, roll.frames.indices.contains(frame.id), roll.frames[frame.id].url == frame.url else { return "Only a merged frame can be edited" }
        return nil
    }

    func canEditMerge(_ frame: Frame) -> Bool { editMergeRefusal(frame) == nil }

    func beginMerge(_ frames: [Frame]) {
        guard canMerge(frames) else { return }
        merging.session = .frames(frames.map(\.url))
        openMergeDialog(.frames(frames.map(\.url)))
    }

    func beginMergeBrackets() {
        guard mergeBracketsRefusal == nil else { return }
        merging.session = .brackets(merging.brackets)
        openMergeDialog(.brackets(merging.brackets))
    }

    func beginEditMerge(_ frame: Frame) {
        guard canEditMerge(frame) else { return }
        merging.session = .edit(frame.url)
        openMergeDialog(.edit(frame.url))
    }

    func endMerge() {
        guard merging.dialog != nil || merging.session != nil else { return }
        merging.dialog?.close()
        merging.dialog = nil
        merging.session = nil
    }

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

    func noteMergeFacts() {
        let now = mergeFacts()
        if now != merging.facts { merging.facts = now }
    }

    func followMergeFacts() {
        let now = withObservationTracking { mergeFacts() } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.followMergeFacts() }
        }
        if now != merging.facts { merging.facts = now }
    }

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

    private func noteFramesReplaced() {
        guard let roll, let entry = bookmarks.roll(atPath: roll.folder.path),
              bookmarks.updateRoll(id: entry.id, { $0.count(raws: roll.rawCount, shown: roll.frames.count) }) != nil else { return }
        library = bookmarks.rolls
        invalidateLibraryCovers(entry.id)
        noteInLibrary(roll)
    }

    var mergeConfirmRefusal: String? {
        guard let dialog = merging.dialog else { return "No merge is open" }
        if let block = mergeWorkBlock("merged") { return block }
        guard roll?.folder == dialog.rollFolder else { return "Open a roll to work with its frames" }
        switch dialog.kind {
        case .brackets:
            if dialog.openRow != nil { return nil }
            if !dialog.isPlanned { return "The brackets are still being lined up" }
            return dialog.tickedRows.isEmpty ? "Select the brackets to merge" : nil
        case .frames, .edit:
            guard let row = dialog.shownRow else { return "No merge is open" }
            if let refusal = row.refusal { return refusal }
            return row.canMerge ? nil : "The frames are still being lined up"
        }
    }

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
            let left = Set(dialog.rows.filter { !($0.isTicked && $0.canMerge) }.flatMap { $0.frames.map(\.url) })
            endMerge()
            if !left.isEmpty { declineBrackets(among: left) }
            performMerges(plans, several: true)
        case .edit(let merged):
            guard let plan = dialog.shownRow?.plan else { return }
            endMerge()
            guard let old = merged.merge?.document, !Self.sameMerge(plan.document, old) else { return }
            performMerges([plan], several: false, editing: merged)
        }
    }

    nonisolated static func sameMerge(_ a: MergeDocument, _ b: MergeDocument) -> Bool {
        func included(_ document: MergeDocument) -> Set<String> { Set(document.members.filter(\.isIncluded).map(\.fileName)) }
        return a.members[safe: a.base]?.fileName == b.members[safe: b.base]?.fileName && included(a) == included(b)
            && Set(a.members.map(\.fileName)) == Set(b.members.map(\.fileName))
    }

    func separateFromMergeDialog() {
        guard separateFromMergeDialogRefusal == nil, let merged = merging.dialog?.editing,
              let frame = roll?.frames.first(where: { $0.url == merged.url }) else { return }
        endMerge()
        separateFrames(frame)
    }

    var separateFromMergeDialogRefusal: String? {
        guard let merged = merging.dialog?.editing, roll?.frames.contains(where: { $0.url == merged.url }) == true else {
            return "Only a merged frame can be separated"
        }
        return mergeWorkBlock("separated")
    }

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
                let replaced = editing.map { [$0.url] } ?? plan.members.map(\.url)
                if let blocked = replaced.first(where: { maskSeedUnsaved.contains($0) }) {
                    let blockedName = blocked.deletingPathExtension().lastPathComponent
                    let why = "a missing mask seed or removal patch prevents saving \(blockedName)’s adjustments"
                    Self.mergeLog.error("\(plan.frame.name, privacy: .public) not merged: \(why, privacy: .public)")
                    failures.append((plan.frame.name, why))
                    continue
                }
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

    func stopMerging() {
        merging.act?.stop()
        dismissClipboardNotice()
    }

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

    func showMergeNotice(_ notice: ClipboardNotice, separates: URL? = nil, stopsMerge: Bool = false) {
        merging.offer = separates == nil && !stopsMerge ? nil : MergeNoticeOffer(notice: notice, separates: separates, stopsMerge: stopsMerge)
        showClipboardNotice(notice, for: separates == nil ? nil : .seconds(6))
    }

    var mergeNoticeOffer: MergeNoticeOffer? {
        guard let offer = merging.offer, offer.notice == clipboardNotice else { return nil }
        return offer
    }

    func separateFromNotice() {
        guard let url = mergeNoticeOffer?.separates, let frame = roll?.frames.first(where: { $0.url == url }) else { return }
        dismissClipboardNotice()
        separateFrames(frame)
    }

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

    func arrivingPicture(for frame: Frame, pixelSize: Int) -> CGImage? {
        guard frame.isMerged, let pictures = merging.arriving[frame.url] else { return nil }
        return pictures[pixelSize] ?? pictures.max { $0.key < $1.key }?.value
    }

    func forgetArrivingPicture(for frame: Frame) {
        merging.arriving[frame.url] = nil
    }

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

    var bracketNotice: (line: String, frames: String)? {
        guard workspacePage == .roll, !isFrameOpen, merging.session == nil, let declined = merging.declined else { return nil }
        let brackets = merging.brackets
        guard brackets.contains(where: { !declined.contains($0.names) }) else { return nil }
        let line = brackets.count == 1 ? "1 bracket in this roll" : "\(brackets.count) brackets in this roll"
        return (line, Self.framesText(brackets.reduce(0) { $0 + $1.count }))
    }

    func declineBrackets() {
        declineBrackets(among: nil)
    }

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

    var brokenMergeNotices: [BrokenMerge] {
        (roll?.brokenMerges ?? []).filter { !merging.dismissedBroken.contains(Self.brokenMergeKey($0)) }
    }

    func dismissBrokenMerge(_ broken: BrokenMerge) {
        merging.dismissedBroken.insert(Self.brokenMergeKey(broken))
    }

    nonisolated static func brokenMergeKey(_ broken: BrokenMerge) -> String {
        broken.document.path + "\n" + (broken.member ?? "")
    }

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

    static func stopsText(_ stops: Double) -> String {
        let tenths = (stops * 10).rounded() / 10
        if tenths == 0 { return "0 EV" }
        let magnitude = abs(tenths)
        let number = magnitude == magnitude.rounded() ? String(Int(magnitude)) : String(format: "%.1f", magnitude)
        return (tenths < 0 ? "\u{2212}" : "+") + number + " EV"
    }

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

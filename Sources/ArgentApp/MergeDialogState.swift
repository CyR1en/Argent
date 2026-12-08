import AppKit
import ArgentCore
import ArgentRoll
import Foundation
import os

// The merge dialog's state (docs/bracket-merge-plan.md, 4.2): the brackets it shows, what the planner made of each, the
// ticks, the base and the pictures, and the planner it asks, on a thread of its own. The views are `MergeDialog.swift`;
// what Merge and Done do to the roll is RollModel+Merge.

// MARK: - The planner's thread

/// The dialog's planner (`MergePlanner`), made on first use and asked on one serial thread of its own: one plan, replan or
/// render at a time, as a planner asks, and none on the main actor or the cooperative pool's threads, which its reads,
/// decodes and fits would hold for seconds. It goes with the dialog, and the planner's GPU context with it.
final class MergeLane: @unchecked Sendable {
    private let queue = DispatchQueue(label: "camera.argent.Argent.merge-planner", qos: .userInitiated)
    private let make: @Sendable () throws -> MergePlanner
    /// Read and written on `queue` only.
    private var planner: MergePlanner?

    init(make: @escaping @Sendable () throws -> MergePlanner) {
        self.make = make
    }

    /// `work` with the planner, on the lane's thread, after the work asked before it.
    func run<T: Sendable>(_ work: @escaping @Sendable (MergePlanner) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result {
                    let planner = try self.planner ?? self.make()
                    self.planner = planner
                    return try work(planner)
                })
            }
        }
    }
}

/// A stop asked for, read between a planner's steps (`MergePlanner.plan`'s `stopped`) and a merge's: set once, from any
/// thread.
final class MergeStop: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    var isStopped: Bool { lock.withLock { stopped } }

    func stop() { lock.withLock { stopped = true } }
}

/// What the dialog's pictures are printed with: the base's stock and settings as the sheet prints the base, in the space the
/// sheet shows, so the merged picture is the merged frame as it will first print, its starting point being the base's
/// (`MergeWriter`). Without the base's removals, which the merged frame does not take.
struct MergeLook: Sendable {
    var stock: Stock
    var settings: DevelopSettings
    var space: OutputSpace
    /// The base, the stock and the settings, for knowing a picture made with another look.
    var key: String
}

// MARK: - The dialog

/// One bracket in the dialog: its frames, what the planner made of them, the ticks and the base as asked, and its pictures.
struct MergeRow: Identifiable {
    enum Phase: Equatable {
        /// Not planned yet: a bracket of Merge Brackets… waiting for the ones before it.
        case waiting
        /// Being read, decoded and fitted.
        case planning
        /// Planned; `refusal` says whether the ticks asked for can merge.
        case planned
        /// Planned again for another base or other ticks, from the decodes the plan holds.
        case replanning
        /// The planner refused it, and it cannot be merged (`refusal`).
        case refused
    }

    let id: Int
    /// In capture order, as the roll has them; for Edit Merge, the merged frame's members.
    let frames: [Frame]
    /// The base by headers (`BracketFinder`), for Merge Brackets…; the planner's own rule otherwise.
    let bracketBase: URL?
    var phase: Phase = .waiting
    /// The last plan that held, the one Merge writes when `refusal` is `nil`.
    var plan: MergePlanner.Plan?
    /// Why the frames as ticked cannot be merged: the planner's line. With a plan, the ticks asked for are refused and the
    /// plan is the last that held.
    var refusal: String?
    /// Merge Brackets…'s tick on the row: on for a bracket planned, off for one refused.
    var isTicked = true
    /// The ticks and the base as asked, which a tick refused leaves shown.
    var asked: Set<URL> = []
    var askedBase: URL?
    /// The base's picture from the sheet, while the planner works.
    var basePicture: CGImage?
    /// The plan's merged picture through the base's look, and the look it was made with.
    var picture: CGImage?
    var pictureLook: String?
    /// The moved mask as an alpha-only picture, for Show.
    var moved: CGImage?
    /// Each member alone at its own exposure, through the base's look: its tile, and the picture while it is pressed and
    /// held. Made once the plan's merged picture is up, and again for another look.
    var held: [URL: CGImage] = [:]
    var heldLook: String?
    /// Reading and decoding: frames done of all of them.
    var progress: MergePlanner.Progress?

    init(id: Int, frames: [Frame], bracketBase: URL? = nil) {
        self.id = id
        self.frames = frames
        self.bracketBase = bracketBase
        asked = Set(frames.map(\.url))
        askedBase = bracketBase
    }

    /// The frames merged, as the plan has them; ticked by the planner's document, or as asked while it plans them again and
    /// once a tick is refused.
    func isIncluded(_ url: URL) -> Bool {
        if refusal != nil || plan == nil || phase == .replanning { return asked.contains(url) && !isLeftOut(url) }
        return plan?.document.members.first { $0.fileName == url.lastPathComponent }?.isIncluded ?? false
    }

    /// Why the planner left `url` out, with its line; `nil` for a member it took.
    func leftOut(_ url: URL) -> MergePlanner.LeftOut? {
        plan?.leftOut.first { $0.url.lastPathComponent == url.lastPathComponent }
    }

    func isLeftOut(_ url: URL) -> Bool { leftOut(url) != nil }

    /// The base: the plan's, or as asked while it plans again and once one is refused; by headers before the planner has
    /// said, as it will pick it.
    var base: URL? {
        if refusal != nil || phase == .replanning, let askedBase { return askedBase }
        return plan?.frame.baseURL ?? askedBase ?? frames[safe: Self.headerBase(frames)]?.url
    }

    /// The base by headers, as `MergePlanner` picks it when none is asked for: the exposure compensation nearest 0, the
    /// middle exposure of a tie, the darker of two middles.
    static func headerBase(_ frames: [Frame]) -> Int {
        guard !frames.isEmpty else { return 0 }
        var candidates = Array(frames.indices)
        let biases = frames.compactMap(\.info.exposureBias)
        if biases.count == frames.count, let closest = biases.map(abs).min() {
            candidates = frames.indices.filter { abs(frames[$0].info.exposureBias!) == closest }
        }
        let ordered = candidates.sorted {
            ((BracketFinder.exposure(frames[$0].info) ?? 0), $0) < ((BracketFinder.exposure(frames[$1].info) ?? 0), $1)
        }
        return ordered[(ordered.count - 1) / 2]
    }

    /// The frames the merge takes in now.
    var includedCount: Int {
        plan.map { $0.document.members.filter(\.isIncluded).count } ?? frames.count
    }

    /// Whether Merge can write this row now.
    var canMerge: Bool { phase == .planned && refusal == nil && plan != nil }
}

/// The merge dialog over the roll while a merge is asked for (`RollModel.mergeSession`): one bracket of Merge Selected
/// Frames…, a merged frame's of Edit Merge…, or every bracket of Merge Brackets…, a row each.
@MainActor @Observable final class MergeDialog {
    enum Kind: Equatable {
        case frames
        case brackets
        /// Edit Merge… of this merged frame, as the roll had it when the dialog opened.
        case edit(Frame)
    }

    /// The picture's longer side in pixels: the card's 472-point picture at 2x, rounded up (the mockups' card, 520 points
    /// wide less its 24-point margins).
    nonisolated static let pictureSide = 1024

    let id = UUID()
    let kind: Kind
    /// The roll's folder when the dialog opened, checked before writing.
    let rollFolder: URL
    var rows: [MergeRow]
    /// The bracket Merge Brackets… shows as one, opened from its row; `nil` for the list. Always 0 for one bracket.
    var openRow: Int?
    /// The member pressed and held, whose picture shows alone.
    var held: URL?
    /// Show: the moved mask over the picture.
    var showsMoved = false
    /// The row the planner is on, for "Lining up brackets… 2 of 3".
    var planningRow: Int?

    @ObservationIgnored let lane: MergeLane
    @ObservationIgnored let stop = MergeStop()
    @ObservationIgnored var work: Task<Void, Never>?
    /// The latest replan asked for, which supersedes those before it.
    @ObservationIgnored var replans = 0
    @ObservationIgnored var replanTask: Task<Void, Never>?

    init(kind: Kind, rollFolder: URL, rows: [MergeRow], lane: MergeLane) {
        self.kind = kind
        self.rollFolder = rollFolder
        self.rows = rows
        self.lane = lane
        openRow = kind == .brackets ? nil : 0
    }

    var isEditing: Bool {
        if case .edit = kind { return true }
        return false
    }

    /// The merged frame Edit Merge… edits.
    var editing: Frame? {
        if case .edit(let frame) = kind { return frame }
        return nil
    }

    /// The row shown as one bracket.
    var shownRow: MergeRow? { openRow.flatMap { rows.indices.contains($0) ? rows[$0] : nil } }

    /// Whether every row has been planned or refused.
    var isPlanned: Bool { rows.allSatisfy { $0.phase != .waiting && $0.phase != .planning } }

    /// The rows Merge Brackets… merges: ticked and planned.
    var tickedRows: [MergeRow] { rows.filter { $0.isTicked && $0.canMerge } }

    /// Stops what the planner is doing for the dialog, and whatever it was asked next.
    func close() {
        stop.stop()
        work?.cancel()
        replanTask?.cancel()
    }
}

// MARK: - The dialog's flow

extension RollModel {
    nonisolated private static let dialogLog = Logger(subsystem: "camera.argent.Argent", category: "merge")

    /// The merge dialog up now, if any.
    var mergeDialog: MergeDialog? { merging.dialog }

    /// Opens the dialog on `session` and starts the planner on its first bracket.
    func openMergeDialog(_ session: MergeSession) {
        merging.dialog?.close()
        guard let roll else { return }
        let byURL = Dictionary(roll.frames.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
        let kind: MergeDialog.Kind, rows: [MergeRow]
        switch session {
        case .frames(let urls):
            kind = .frames
            // In capture order: the roll's.
            rows = [MergeRow(id: 0, frames: urls.compactMap { byURL[$0] }.sorted { $0.id < $1.id })]
        case .brackets(let brackets):
            kind = .brackets
            rows = brackets.enumerated().map { index, bracket in
                MergeRow(id: index, frames: bracket.frames.compactMap { byURL[$0] }, bracketBase: bracket.base)
            }
        case .edit(let url):
            guard let merged = byURL[url], let merge = merged.merge else { return }
            kind = .edit(merged)
            let members = merge.members.enumerated().map { Frame(id: $0.offset, url: $0.element.url, info: $0.element.info) }
            var row = MergeRow(id: 0, frames: members, bracketBase: merge.base.url)
            row.asked = Set(zip(merge.document.members, members).filter { $0.0.isIncluded }.map(\.1.url))
            rows = [row]
        }
        let choices = films?.decoderChoices ?? DecoderChoices(), make = merging.makePlanner
        let dialog = MergeDialog(kind: kind, rollFolder: roll.folder, rows: rows, lane: MergeLane { try make(choices) })
        merging.dialog = dialog
        dialog.work = Task { [weak self] in await self?.planDialog(dialog) }
    }

    /// Plans each row in turn: a bracket alone keeps its decodes for the ticks and the base; Merge Brackets…'s rows let theirs
    /// go once planned, and a row opened plans again (`openMergeRow`).
    private func planDialog(_ dialog: MergeDialog) async {
        for index in dialog.rows.indices {
            guard merging.dialog === dialog, !dialog.stop.isStopped, !Task.isCancelled else { return }
            await planRow(index, of: dialog, keepsDecodes: dialog.kind != .brackets)
        }
        if merging.dialog === dialog { dialog.planningRow = nil }
    }

    /// Plans `dialog.rows[index]` afresh: on the base asked for, then with the ticks asked for when they are not the plan's.
    private func planRow(_ index: Int, of dialog: MergeDialog, keepsDecodes: Bool) async {
        guard dialog.rows.indices.contains(index) else { return }
        let row = dialog.rows[index]
        dialog.rows[index].phase = .planning
        dialog.rows[index].progress = nil
        dialog.planningRow = index
        if keepsDecodes { showBasePicture(of: index, in: dialog) }
        let frames = row.frames, base = row.askedBase, asked = row.asked, stop = dialog.stop
        let editing = row.id == 0 ? dialog.editing : nil
        let reported: @Sendable (MergePlanner.Progress) -> Void = { progress in
            Task { @MainActor in
                guard dialog.rows.indices.contains(index), dialog.rows[index].phase == .planning else { return }
                dialog.rows[index].progress = progress
            }
        }
        let started = ContinuousClock.now
        do {
            let plan = try await dialog.lane.run { planner in
                var plan: MergePlanner.Plan
                if let editing {
                    plan = try planner.plan(editing: editing, progress: reported, stopped: { stop.isStopped })
                    // A row opened again after a tick keeps the ticks.
                    let included = Set(plan.document.members.filter(\.isIncluded).map(\.fileName))
                    if included != Set(asked.map(\.lastPathComponent)) {
                        plan = try planner.replan(plan, base: base, included: asked, stopped: { stop.isStopped })
                    }
                } else {
                    plan = try planner.plan(frames, base: base, progress: reported, stopped: { stop.isStopped })
                    let included = Set(plan.document.members.filter(\.isIncluded).map(\.fileName))
                    let wanted = Set(asked.filter { url in !plan.leftOut.contains { $0.url.lastPathComponent == url.lastPathComponent } }
                        .map(\.lastPathComponent))
                    if included != wanted, wanted.count >= 2 {
                        plan = (try? planner.replan(plan, included: asked, stopped: { stop.isStopped })) ?? plan
                    }
                }
                return keepsDecodes ? plan : plan.withoutDecodes()
            }
            guard merging.dialog === dialog, dialog.rows.indices.contains(index) else { return }
            Self.dialogLog.info("planned \(plan.frame.name, privacy: .public) in \(ContinuousClock.now - started, privacy: .public)")
            // A bracket of Merge Brackets… closed back to the list while it planned keeps no decodes and no picture.
            let shown = !keepsDecodes || dialog.kind != .brackets || dialog.openRow == index
            dialog.rows[index].plan = shown ? plan : plan.withoutDecodes()
            dialog.rows[index].refusal = nil
            dialog.rows[index].phase = .planned
            dialog.rows[index].progress = nil
            dialog.rows[index].askedBase = plan.frame.baseURL
            dialog.rows[index].asked = Set(plan.members.map(\.url).filter { url in
                plan.document.members.first { $0.fileName == url.lastPathComponent }?.isIncluded == true
            })
            if keepsDecodes, shown { await renderMergePicture(of: index, in: dialog) }
        } catch {
            guard merging.dialog === dialog, dialog.rows.indices.contains(index) else { return }
            if case MergePlanner.Refusal.stopped = error { return }
            Self.dialogLog.notice("not planned: \(error.localizedDescription, privacy: .public)")
            dialog.rows[index].refusal = Self.mergeLine(error)
            dialog.rows[index].phase = .refused
            dialog.rows[index].isTicked = false
            dialog.rows[index].progress = nil
        }
    }

    /// What the dialog says of an error: the planner's or the writer's own line, which names the frame.
    nonisolated static func mergeLine(_ error: any Error) -> String {
        if let refusal = error as? MergePlanner.Refusal { return refusal.description }
        if let failure = error as? MergeWriter.Failure { return failure.description }
        return error.localizedDescription
    }

    /// The look the dialog prints a merge on `base` with: the base's stock and settings as the sheet has them, or for Edit
    /// Merge, the merged frame's own. Removals are retained when Edit Merge keeps the same base (matching `MergeWriter`),
    /// and stripped for new merges or when Edit Merge changes base.
    func mergeLook(base url: URL) -> MergeLook? {
        let frame: Frame?
        let keepsRemovals: Bool
        if let editing = mergeDialog?.editing {
            frame = roll?.frames.first(where: { $0.url == editing.url }) ?? editing
            keepsRemovals = editing.baseURL.lastPathComponent.lowercased() == url.lastPathComponent.lowercased()
        } else {
            frame = roll?.frames.first(where: { $0.url.lastPathComponent == url.lastPathComponent })
                ?? mergeDialog?.rows.lazy.flatMap(\.frames).first(where: { $0.url.lastPathComponent == url.lastPathComponent })
            keepsRemovals = false
        }
        guard let frame, let films else { return nil }
        let index = stockIndex(for: frame)
        guard let installed = films.stocks[safe: index] else { return nil }
        let installedDigest = stockDigests[safe: index] ?? installed.digest
        var effectiveManual = manualEdits[frame.url]
        if !keepsRemovals, var manual = effectiveManual {
            manual.adjustments = manual.adjustments.withoutRemovals
            effectiveManual = manual.isEmpty ? nil : manual
        }
        let (stock, digest) = archivedBaselineStock(for: effectiveManual, installed: installed, digest: installedDigest)
        var settings = settings(for: frame, stock: stock, digest: digest, manual: effectiveManual,
                                recordedRender: effectiveManual == nil ? nil : manualRecipes[frame.url]?.render)
        if !keepsRemovals, !settings.manual.adjustments.lens.removals.isEmpty {
            let manual = settings.manual
            if let stripped = try? ManualRenderSettings(adjustments: manual.adjustments.withoutRemovals,
                                                        referenceStops: manual.referenceStops, version: manual.version) {
                settings.manual = stripped
            }
        }
        // A new merge is a new frame, whose recipe takes the current output gamut mapping (`MergeWriter`); Edit Merge keeps the
        // merged frame's own.
        if mergeDialog?.editing == nil { settings.outputGamut = .current }
        let key = "\(frame.url.lastPathComponent)|\(url.lastPathComponent)|\(index)|\(digest)|\(settings.hashValue)|\(output.space.rawValue)"
        return MergeLook(stock: stock, settings: settings, space: output.space, key: key)
    }

    /// The base's picture from the sheet's decode, put up while the planner works.
    private func showBasePicture(of index: Int, in dialog: MergeDialog) {
        guard let films, let url = dialog.rows[index].base,
              let base = dialog.rows[index].frames.first(where: { $0.url == url }) ?? dialog.rows[index].frames.first,
              dialog.rows[index].picture == nil else { return }
        // The sheet's members are frames of the roll; Edit Merge's are not, and its merged frame's own film stands for them.
        let shown = dialog.editing.map { editing in roll?.frames.first { $0.url == editing.url } ?? editing } ?? base
        let stock = stockIndex(for: shown), settings = settings(for: shown, stock: stock), space = output.space
        let archivedStock = previewStock(for: shown, stock: stock)
        Task { [weak self] in
            let image = await films.film(shown, stock: stock, stockOverride: archivedStock, settings: settings, space: space,
                                         maxPixelSize: MergeDialog.pictureSide, priority: .high)
            guard let self, merging.dialog === dialog, dialog.rows.indices.contains(index), let image else { return }
            dialog.rows[index].basePicture = image
        }
    }

    /// The plan's merged picture through the base's look, and its moved mask, on the planner's thread.
    func renderMergePicture(of index: Int, in dialog: MergeDialog) async {
        guard dialog.rows.indices.contains(index), let plan = dialog.rows[index].plan,
              let look = mergeLook(base: plan.frame.baseURL) else { return }
        let stop = dialog.stop, document = plan.document
        let library = recipeLibrary
        let needsPatches = look.settings.manual.adjustments.removals.contains(where: \.isOn)
        do {
            let (picture, moved) = try await dialog.lane.run { planner in
                guard !stop.isStopped else { throw MergePlanner.Refusal.stopped }
                let patches: (any RemovalPatchSource)? = needsPatches ? PatchStore(library: library).source() : nil
                let picture = try FilmPreviews.film(of: plan.preview, stock: look.stock, settings: look.settings, space: look.space,
                                                    maxPixelSize: MergeDialog.pictureSide, gpu: planner.gpu, patches: patches)
                let moved = plan.movedCoverage().flatMap { MaskOverlayStore.image(of: $0.bytes, width: $0.width, height: $0.height) }
                return (picture, moved)
            }
            guard merging.dialog === dialog, dialog.rows.indices.contains(index), dialog.rows[index].plan?.document == document,
                  dialog.kind != .brackets || dialog.openRow == index else { return }
            dialog.rows[index].picture = picture
            dialog.rows[index].pictureLook = look.key
            dialog.rows[index].moved = moved
        } catch {
            if case MergePlanner.Refusal.stopped = error { return }
            Self.dialogLog.error("merged picture not made: \(error.localizedDescription, privacy: .public)")
            return
        }
        await renderMemberPictures(of: index, in: dialog, look: look)
    }

    /// Each member alone, at its own exposure through `look`, from the plan's decodes: the tiles, and what press and hold
    /// shows. Kept while the look is the same, as the decodes are the plan's whatever is ticked.
    private func renderMemberPictures(of index: Int, in dialog: MergeDialog, look: MergeLook) async {
        guard dialog.rows.indices.contains(index), let plan = dialog.rows[index].plan, plan.holdsDecodes else { return }
        if dialog.rows[index].heldLook != look.key {
            dialog.rows[index].held = [:]
            dialog.rows[index].heldLook = look.key
        }
        let wanted = dialog.rows[index].frames.map(\.url).filter { dialog.rows[index].held[$0] == nil }
        guard !wanted.isEmpty else { return }
        let stop = dialog.stop, started = ContinuousClock.now
        let pictures = try? await dialog.lane.run { planner -> [URL: CGImage] in
            var made: [URL: CGImage] = [:]
            for url in wanted {
                guard !stop.isStopped else { throw MergePlanner.Refusal.stopped }
                guard let member = plan.decode(of: url) else { continue }
                made[url] = try FilmPreviews.film(of: member, stock: look.stock, settings: look.settings, space: look.space,
                                                  maxPixelSize: MergeDialog.pictureSide, gpu: planner.gpu)
            }
            return made
        }
        guard let pictures, merging.dialog === dialog, dialog.rows.indices.contains(index),
              dialog.rows[index].heldLook == look.key, dialog.kind != .brackets || dialog.openRow == index else { return }
        Self.dialogLog.info("\(pictures.count) frames alone made in \(ContinuousClock.now - started, privacy: .public)")
        dialog.rows[index].held.merge(pictures) { _, new in new }
    }

    // MARK: Ticks, the base and press and hold

    /// A click on a member's tick: the member leaves the merge or comes back, and the picture follows, from the decodes
    /// the plan holds. A member the planner left out stays out.
    func toggleMergeMember(_ url: URL) {
        guard let dialog = merging.dialog, let index = dialog.openRow, dialog.rows.indices.contains(index) else { return }
        let row = dialog.rows[index]
        guard row.plan?.holdsDecodes == true, !row.isLeftOut(url), url != row.base, row.frames.contains(where: { $0.url == url })
        else { return }
        var asked = row.asked
        if asked.contains(url) { asked.remove(url) } else { asked.insert(url) }
        replanRow(index, of: dialog, base: row.base, included: asked)
    }

    /// A member's Use as Base: the merge takes its exposure, moment and framing from `url`, which it takes in.
    func useMergeBase(_ url: URL) {
        guard let dialog = merging.dialog, let index = dialog.openRow, dialog.rows.indices.contains(index) else { return }
        let row = dialog.rows[index]
        guard row.plan?.holdsDecodes == true, !row.isLeftOut(url), url != row.base, row.frames.contains(where: { $0.url == url })
        else { return }
        replanRow(index, of: dialog, base: url, included: row.asked.union([url]))
    }

    private func replanRow(_ index: Int, of dialog: MergeDialog, base: URL?, included: Set<URL>) {
        guard let plan = dialog.rows[index].plan else { return }
        dialog.rows[index].asked = included
        dialog.rows[index].askedBase = base
        dialog.rows[index].phase = .replanning
        dialog.replans += 1
        let generation = dialog.replans, stop = dialog.stop, previous = dialog.replanTask
        dialog.replanTask = Task { [weak self] in
            await previous?.value
            guard let self, merging.dialog === dialog, generation == dialog.replans, !stop.isStopped else { return }
            do {
                let started = ContinuousClock.now
                let new = try await dialog.lane.run { planner in
                    try planner.replan(plan, base: base, included: included, stopped: { stop.isStopped })
                }
                guard merging.dialog === dialog, dialog.rows.indices.contains(index) else { return }
                Self.dialogLog.info("planned again in \(ContinuousClock.now - started, privacy: .public)")
                // A later tick's plan is made from this one's decodes all the same; only the latest is shown.
                guard generation == dialog.replans else { return }
                dialog.rows[index].plan = new
                dialog.rows[index].refusal = nil
                await renderMergePicture(of: index, in: dialog)
                if generation == dialog.replans { dialog.rows[index].phase = .planned }
            } catch {
                guard merging.dialog === dialog, dialog.rows.indices.contains(index), generation == dialog.replans else { return }
                if case MergePlanner.Refusal.stopped = error { return }
                dialog.rows[index].refusal = Self.mergeLine(error)
                dialog.rows[index].phase = .planned
            }
        }
    }

    /// A member pressed and held: its picture alone, through the base's look, in place of the merge's until it is let go
    /// (`nil`), as Space shows the neutral RAW.
    func holdMergeMember(_ url: URL?) {
        guard let dialog = merging.dialog else { return }
        dialog.held = url
        guard let url, let index = dialog.openRow, dialog.rows.indices.contains(index), dialog.rows[index].held[url] == nil,
              let plan = dialog.rows[index].plan, plan.decode(of: url) != nil,
              let look = mergeLook(base: plan.frame.baseURL), dialog.rows[index].heldLook == nil || dialog.rows[index].heldLook == look.key
        else { return }
        let stop = dialog.stop
        Task { [weak self] in
            let image = try? await dialog.lane.run { planner in
                guard !stop.isStopped, let member = plan.decode(of: url) else { throw MergePlanner.Refusal.stopped }
                return try FilmPreviews.film(of: member, stock: look.stock, settings: look.settings, space: look.space,
                                             maxPixelSize: MergeDialog.pictureSide, gpu: planner.gpu)
            }
            guard let self, merging.dialog === dialog, dialog.rows.indices.contains(index), let image else { return }
            dialog.rows[index].heldLook = look.key
            dialog.rows[index].held[url] = image
        }
    }

    /// Show and Hide: the moved mask over the picture.
    func showMergeMovement(_ shows: Bool) {
        merging.dialog?.showsMoved = shows
    }

    // MARK: Merge Brackets…'s rows

    /// Merge Brackets…'s tick on a row: on for a bracket the planner took, which Merge merges.
    func tickMergeRow(_ index: Int, _ isOn: Bool) {
        guard let dialog = merging.dialog, dialog.rows.indices.contains(index), dialog.rows[index].canMerge || !isOn else { return }
        dialog.rows[index].isTicked = isOn
    }

    /// A click on a row of Merge Brackets…: the card shows that bracket as one, its ticks and base, planned again with its
    /// decodes, which the list let go.
    func openMergeRow(_ index: Int) {
        guard let dialog = merging.dialog, dialog.kind == .brackets, dialog.openRow == nil, dialog.rows.indices.contains(index),
              dialog.rows[index].plan != nil, dialog.rows[index].phase == .planned else { return }
        dialog.openRow = index
        dialog.held = nil
        dialog.showsMoved = false
        let previous = dialog.work
        dialog.work = Task { [weak self] in
            await previous?.value
            guard let self, merging.dialog === dialog, dialog.openRow == index else { return }
            if dialog.rows[index].plan?.holdsDecodes != true { await planRow(index, of: dialog, keepsDecodes: true) }
            if dialog.openRow == index { dialog.planningRow = nil }
        }
    }

    /// Back to the list from a bracket opened: its plan lets its decodes go, and keeps its ticks and base.
    func closeMergeRow() {
        guard let dialog = merging.dialog, dialog.kind == .brackets, let index = dialog.openRow else { return }
        dialog.openRow = nil
        dialog.held = nil
        dialog.showsMoved = false
        dialog.replanTask?.cancel()
        dialog.replans += 1
        guard dialog.rows.indices.contains(index) else { return }
        if dialog.rows[index].phase == .replanning || dialog.rows[index].phase == .planning {
            dialog.rows[index].phase = dialog.rows[index].plan == nil ? .refused : .planned
        }
        dialog.rows[index].plan = dialog.rows[index].plan?.withoutDecodes()
        dialog.rows[index].picture = nil
        dialog.rows[index].basePicture = nil
        dialog.rows[index].moved = nil
        dialog.rows[index].held = [:]
        dialog.rows[index].heldLook = nil
        if let plan = dialog.rows[index].plan {
            // Ticks that cannot merge, or a plan asked for and not yet made, go back to the last plan that held.
            dialog.rows[index].refusal = nil
            dialog.rows[index].askedBase = plan.frame.baseURL
            dialog.rows[index].asked = Set(plan.members.map(\.url).filter { url in
                plan.document.members.first { $0.fileName == url.lastPathComponent }?.isIncluded == true
            })
        }
        if !dialog.rows[index].canMerge { dialog.rows[index].isTicked = false }
    }
}

import AppKit
import ArgentCore
import ArgentRoll
import Foundation
import os

final class MergeLane: @unchecked Sendable {
    private let queue = DispatchQueue(label: "camera.argent.Argent.merge-planner", qos: .userInitiated)
    private let make: @Sendable () throws -> MergePlanner
    private var planner: MergePlanner?

    init(make: @escaping @Sendable () throws -> MergePlanner) {
        self.make = make
    }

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

final class MergeStop: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    var isStopped: Bool { lock.withLock { stopped } }

    func stop() { lock.withLock { stopped = true } }
}

struct MergeLook: Sendable {
    var stock: Stock
    var settings: DevelopSettings
    var space: OutputSpace
    var key: String
}

struct MergeRow: Identifiable {
    enum Phase: Equatable {
        case waiting
        case planning
        case planned
        case replanning
        case refused
    }

    let id: Int
    let frames: [Frame]
    let bracketBase: URL?
    var phase: Phase = .waiting
    var plan: MergePlanner.Plan?
    var refusal: String?
    var isTicked = true
    var asked: Set<URL> = []
    var askedBase: URL?
    var basePicture: CGImage?
    var picture: CGImage?
    var pictureLook: String?
    var moved: CGImage?
    var held: [URL: CGImage] = [:]
    var heldLook: String?
    var progress: MergePlanner.Progress?

    init(id: Int, frames: [Frame], bracketBase: URL? = nil) {
        self.id = id
        self.frames = frames
        self.bracketBase = bracketBase
        asked = Set(frames.map(\.url))
        askedBase = bracketBase
    }

    func isIncluded(_ url: URL) -> Bool {
        if refusal != nil || plan == nil || phase == .replanning { return asked.contains(url) && !isLeftOut(url) }
        return plan?.document.members.first { $0.fileName == url.lastPathComponent }?.isIncluded ?? false
    }

    func leftOut(_ url: URL) -> MergePlanner.LeftOut? {
        plan?.leftOut.first { $0.url.lastPathComponent == url.lastPathComponent }
    }

    func isLeftOut(_ url: URL) -> Bool { leftOut(url) != nil }

    var base: URL? {
        if refusal != nil || phase == .replanning, let askedBase { return askedBase }
        return plan?.frame.baseURL ?? askedBase ?? frames[safe: Self.headerBase(frames)]?.url
    }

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

    var includedCount: Int {
        plan.map { $0.document.members.filter(\.isIncluded).count } ?? frames.count
    }

    var canMerge: Bool { phase == .planned && refusal == nil && plan != nil }
}

@MainActor @Observable final class MergeDialog {
    enum Kind: Equatable {
        case frames
        case brackets
        case edit(Frame)
    }

    nonisolated static let pictureSide = 1024

    let id = UUID()
    let kind: Kind
    let rollFolder: URL
    var rows: [MergeRow]
    var openRow: Int?
    var held: URL?
    var showsMoved = false
    var planningRow: Int?

    @ObservationIgnored let lane: MergeLane
    @ObservationIgnored let stop = MergeStop()
    @ObservationIgnored var work: Task<Void, Never>?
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

    var editing: Frame? {
        if case .edit(let frame) = kind { return frame }
        return nil
    }

    var shownRow: MergeRow? { openRow.flatMap { rows.indices.contains($0) ? rows[$0] : nil } }

    var isPlanned: Bool { rows.allSatisfy { $0.phase != .waiting && $0.phase != .planning } }

    var tickedRows: [MergeRow] { rows.filter { $0.isTicked && $0.canMerge } }

    func close() {
        stop.stop()
        work?.cancel()
        replanTask?.cancel()
    }
}

extension RollModel {
    nonisolated private static let dialogLog = Logger(subsystem: "camera.argent.Argent", category: "merge")

    var mergeDialog: MergeDialog? { merging.dialog }

    func openMergeDialog(_ session: MergeSession) {
        merging.dialog?.close()
        guard let roll else { return }
        let byURL = Dictionary(roll.frames.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
        let kind: MergeDialog.Kind, rows: [MergeRow]
        switch session {
        case .frames(let urls):
            kind = .frames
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

    private func planDialog(_ dialog: MergeDialog) async {
        for index in dialog.rows.indices {
            guard merging.dialog === dialog, !dialog.stop.isStopped, !Task.isCancelled else { return }
            await planRow(index, of: dialog, keepsDecodes: dialog.kind != .brackets)
        }
        if merging.dialog === dialog { dialog.planningRow = nil }
    }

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

    nonisolated static func mergeLine(_ error: any Error) -> String {
        if let refusal = error as? MergePlanner.Refusal { return refusal.description }
        if let failure = error as? MergeWriter.Failure { return failure.description }
        return error.localizedDescription
    }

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
        if mergeDialog?.editing == nil { settings.outputGamut = .current }
        let key = "\(frame.url.lastPathComponent)|\(url.lastPathComponent)|\(index)|\(digest)|\(settings.hashValue)|\(output.space.rawValue)"
        return MergeLook(stock: stock, settings: settings, space: output.space, key: key)
    }

    private func showBasePicture(of index: Int, in dialog: MergeDialog) {
        guard let films, let url = dialog.rows[index].base,
              let base = dialog.rows[index].frames.first(where: { $0.url == url }) ?? dialog.rows[index].frames.first,
              dialog.rows[index].picture == nil else { return }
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

    func toggleMergeMember(_ url: URL) {
        guard let dialog = merging.dialog, let index = dialog.openRow, dialog.rows.indices.contains(index) else { return }
        let row = dialog.rows[index]
        guard row.plan?.holdsDecodes == true, !row.isLeftOut(url), url != row.base, row.frames.contains(where: { $0.url == url })
        else { return }
        var asked = row.asked
        if asked.contains(url) { asked.remove(url) } else { asked.insert(url) }
        replanRow(index, of: dialog, base: row.base, included: asked)
    }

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

    func showMergeMovement(_ shows: Bool) {
        merging.dialog?.showsMoved = shows
    }

    func tickMergeRow(_ index: Int, _ isOn: Bool) {
        guard let dialog = merging.dialog, dialog.rows.indices.contains(index), dialog.rows[index].canMerge || !isOn else { return }
        dialog.rows[index].isTicked = isOn
    }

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
            dialog.rows[index].refusal = nil
            dialog.rows[index].askedBase = plan.frame.baseURL
            dialog.rows[index].asked = Set(plan.members.map(\.url).filter { url in
                plan.document.members.first { $0.fileName == url.lastPathComponent }?.isIncluded == true
            })
        }
        if !dialog.rows[index].canMerge { dialog.rows[index].isTicked = false }
    }
}

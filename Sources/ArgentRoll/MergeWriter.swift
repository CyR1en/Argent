import ArgentCore
import CryptoKit
import Foundation

/// Writes a merge `MergePlanner` planned (docs/bracket-merge-plan.md, sections 3.2 and 3.5): its document beside the
/// bracket's first frame, and the merged frame's recipe, its starting point taken from the base. It never writes, moves or
/// renames a raw, and never touches a member's recipe.
///
/// The starting point is the base's recipe as Paste Adjustments copies a frame's whole: its adjustments and masks, its own
/// Rated at, Lab balance, stock, grain, halation, filter and paper grade; not its removals, whose patches are one exposure's
/// pixels, nor its scene-color match, which names the base's raw. Its masks keep their places and names: the merged frame
/// has the base's pixels' places. Its edit keeps the base's pin, bound to the document (`AutomaticBaseline.sourceSHA256`),
/// where Paste would pin anew at the frame's settled aim: the merged frame has no aim until the roll measures it, and its
/// mid-gray sits where the base's does, so the base's aim prints it at the base's level. Update Automatic Baseline pins it
/// at its own. Its measurement and develops are not copied: the merged frame is measured as one frame when it arrives.
///
/// Edit Merge writes the new document over the old and rebinds the merged frame's recipe to it, keeping its settings and
/// its edit, and letting go its measurement and develops, which were of the old merge.
///
/// Nothing is written until everything can be: the document's name must be free (or the old document unchanged since it
/// was planned), the folder writable, every member still the raw planned, the recipe whole. If the recipe cannot be saved
/// after the document is written, the document is taken back, or the old one put back, so the folder is as it was.
public enum MergeWriter {
    /// What was written.
    public struct Written: Sendable {
        /// The merged frame as the roll will hold it: its document, members and base's header.
        public var frame: Frame
        /// Its recipe as saved, or `nil` when the base had none to start from.
        public var recipe: Recipe?
        /// Whether the merged frame is flagged, as its base is; written to `flags` when given.
        public var isFlagged: Bool
    }

    /// Where a roll's flags are, for a caller that has the writer copy the base's flag (`write`'s `flags`). The app keeps
    /// its flags itself and passes none: it flags the merged frame from `Written.isFlagged`.
    public struct Flags: Sendable {
        public var store: FlagStore
        public var roll: URL

        public init(store: FlagStore, roll: URL) {
            self.store = store
            self.roll = roll
        }
    }

    public enum Failure: Error, Equatable, CustomStringConvertible, LocalizedError {
        /// Another file has the document's name.
        case exists(String)
        /// The merge edited changed since it was planned.
        case documentChanged(String)
        /// A member is not the raw planned.
        case memberChanged(frame: String, member: String)
        case folderNotWritable(String)
        /// The base's recipe cannot be read, or the merged frame's cannot be saved.
        case recipe(frame: String, reason: String)

        public var description: String {
            switch self {
            case .exists(let name): return "\(name) already exists in this folder"
            case .documentChanged(let name): return "\(name) changed while it was edited"
            case .memberChanged(let frame, let member): return "\(frame) needs \(member) as it was planned, and it has changed"
            case .folderNotWritable(let folder): return "Argent cannot write to \(folder)"
            case .recipe(let frame, let reason): return "\(frame) could not be saved: \(reason)"
            }
        }

        public var errorDescription: String? { description }
    }

    /// Writes `plan`: its document, and its recipe from the base's (`library` holds the recipes, as the roll's).
    /// `baseRecipe` is the base's recipe as the caller holds it, its pending edits saved; when `nil` it is read from beside
    /// the base, or the library. `flags` copies the base's flag to the merged frame there.
    public static func write(_ plan: MergePlanner.Plan, baseRecipe: Recipe? = nil, stock: Stock? = nil,
                             library: URL = RecipeStore.defaultLibrary,
                             recipeWriter: RecipeWriter = .shared, digests: SourceDigests = .shared,
                             flags: Flags? = nil) async throws -> Written {
        let frame = plan.frame, url = plan.documentURL, name = frame.name
        let folder = url.deletingLastPathComponent()
        // Every check before anything is written.
        guard FileManager.default.isWritableFile(atPath: folder.path) else { throw Failure.folderNotWritable(folder.path) }
        let previous: Data?
        let previousVerified: SourceDigests.Verified?
        let carriedArrival: String?
        if let editing = plan.editing {
            guard let data = try? Data(contentsOf: url), let read = try? MergeDocument.decode(data),
                  read == editing.merge?.document else { throw Failure.documentChanged(editing.name) }
            previous = data
            let verified = try? digests.digest(of: url)
            previousVerified = verified
            carriedArrival = verified.flatMap { FrameFiles.arrival(of: url, sha256: $0.sha256) }
        } else {
            if let clash = existingNameClash(for: url, in: folder) { throw Failure.exists(clash) }
            previous = nil
            previousVerified = nil
            carriedArrival = FrameFiles.arrival(of: plan.frame.baseURL, sha256: plan.document.baseMember.sha256)
        }
        for (recorded, member) in zip(plan.document.members, plan.members) {
            guard let stamp = SourceStamp.of(member.url), recorded.isUnchanged(member.url, info: member.info, stamp: stamp, digests: digests),
                  (try? recorded.isSame(member.url, digests: digests)) == true else {
                throw Failure.memberChanged(frame: name, member: recorded.fileName)
            }
        }
        let data = try plan.document.encoded()
        let sha256 = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let prepared: PreparedRecipe?
        do {
            prepared = try prepareStartingRecipe(plan, baseRecipe: baseRecipe, stock: stock, documentSize: data.count, sha256: sha256,
                                                 library: library, digests: digests)
            try prepared?.recipe.validate()
        } catch {
            throw Failure.recipe(frame: name, reason: error.localizedDescription)
        }
        let recipe = prepared?.recipe
        if let recipe {
            let sources = plan.editing.map { [$0.url, plan.frame.baseURL] } ?? [plan.frame.baseURL]
            try importSeeds(recipe, from: sources, library: library, frame: name)
            try importPatches(recipe, from: sources, library: library, frame: name)
        }
        let baseFlagged = flags.flatMap { flagEntry(of: plan.members.first { $0.url == frame.baseURL }, in: $0) } != nil
        let flagged = plan.editing != nil ? flags.flatMap { flagEntry(of: plan.editing, in: $0) } != nil : baseFlagged

        // The document, its arrival identity (if moved from another roll), then the recipe; each taken back if the next fails.
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw Failure.recipe(frame: name, reason: error.localizedDescription)
        }
        var undoArrival: (() -> Void)?
        var saved: Recipe?
        do {
            if let carriedArrival {
                undoArrival = try FrameFiles.recordArrival(identifier: carriedArrival, sha256: sha256, for: url)
            }
            if let prepared {
                // Only authorize replacing a previous sidecar when Edit Merge actually cleared an active edit from a
                // verified recipe for the edited document; mismatched sidecars keep RecipeWriter's sourceChanged guard.
                let released = prepared.clearedActiveEdit ? sha256 : nil
                saved = try await recipeWriter.commit(recipe: prepared.recipe, for: frame, library: library,
                                                      replacing: released, minimumRevision: prepared.priorRevision)
            }
        } catch {
            undoArrival?()
            if let previous { try? previous.write(to: url, options: .atomic) } else { try? FileManager.default.removeItem(at: url) }
            throw Failure.recipe(frame: name, reason: error.localizedDescription)
        }
        if plan.editing != nil, carriedArrival != nil, let previousVerified, previousVerified.sha256 != sha256 {
            try? FrameFiles.removeArrival(beside: url, verified: previousVerified)
        }
        if let flags, flagged, plan.editing == nil { addFlag(frame, documentSize: data.count, to: flags) }
        return Written(frame: frame, recipe: saved, isFlagged: flagged)
    }

    private struct PreparedRecipe {
        var recipe: Recipe
        /// True only when Edit Merge cleared an active manual edit from a recipe verified against the edited document.
        var clearedActiveEdit: Bool
        /// The verified prior revision of the edited document, so the new commit never falls behind older roll snapshots.
        var priorRevision: UInt64
    }

    /// The merged frame's recipe as `write` saves it: from the base's for a new merge, from the merged frame's own for Edit
    /// Merge; `nil` when there is none to start from, and the merged frame then follows its roll.
    static func startingRecipe(_ plan: MergePlanner.Plan, baseRecipe: Recipe?, stock: Stock? = nil, documentSize: Int,
                               sha256: String, library: URL, digests: SourceDigests) throws -> Recipe? {
        try prepareStartingRecipe(plan, baseRecipe: baseRecipe, stock: stock, documentSize: documentSize, sha256: sha256,
                                  library: library, digests: digests)?.recipe
    }

    private static func prepareStartingRecipe(_ plan: MergePlanner.Plan, baseRecipe: Recipe?, stock: Stock?, documentSize: Int,
                                              sha256: String, library: URL, digests: SourceDigests) throws -> PreparedRecipe? {
        let frame = plan.frame
        let source: Recipe?
        let hadVerifiedActiveEdit: Bool
        let priorRevision: UInt64
        if let editing = plan.editing {
            let checked = RecipeStore.checked(for: editing, library: library, digests: digests, check: .readingWhole)
            source = checked?.recipe
            let matched = checked?.source != nil
            hadVerifiedActiveEdit = matched && checked?.recipe.manual != nil
            priorRevision = matched ? (checked?.recipe.editRevision ?? 0) : 0
        } else if let baseRecipe {
            source = baseRecipe
            hadVerifiedActiveEdit = false
            priorRevision = 0
        } else if let base = plan.members.first(where: { $0.url == frame.baseURL }),
                  let checked = RecipeStore.checked(for: base, library: library, digests: digests, check: .readingWhole) {
            // A recipe of another raw under the base's name gives its settings alone (`RecipeStore.checked`).
            source = checked.recipe
            hadVerifiedActiveEdit = false
            priorRevision = 0
        } else {
            source = nil
            hadVerifiedActiveEdit = false
            priorRevision = 0
        }
        guard var recipe = source else { return nil }
        // A new merged frame is new to the app and takes the current output gamut mapping, as the merge dialog shows it
        // (`RollModel.mergeLook`); Edit Merge keeps the merged frame's own.
        if plan.editing == nil { recipe.render.outputGamut = OutputGamut.currentVersion }
        recipe.raw = Recipe.Raw(fileName: plan.documentURL.lastPathComponent, byteCount: documentSize,
                                captureDate: frame.info.captureDate, sha256: sha256)
        recipe.frame.sceneColorMatch = nil
        recipe.analysis = nil
        recipe.printLevel = nil
        recipe.printCast = nil
        recipe.develops = []
        if plan.editing == nil {
            // A new frame: its own edit history from here, and none of the base's held edit, which waits for the base's raw.
            recipe.heldManual = nil
            recipe.editLineage = nil
        }
        // Let RecipeWriter advance the revision on commit rather than reusing the previous document's revision.
        recipe.editRevision = nil
        recipe.editDate = nil
        // New merges inherit no removals from a single RAW (plan 3.2); Edit Merge keeps its own removals while Base stays the same.
        let keepsRemovals = plan.editing != nil && !baseChanged(plan)
        if var manual = recipe.manual {
            if !keepsRemovals { manual.adjustments = manual.adjustments.withoutRemovals }
            if manual.isEmpty {
                recipe.manual = nil
                recipe.render.manual = nil
            } else {
                manual.baseline.sourceSHA256 = sha256
                manual.baseline.baseRender.grainSeed = manual.baseline.baseRender.grainSeed.map { _ in frame.grainSeed }
                if manual.baseline.origin == .auto, let shift = baseExposureShift(plan),
                   let stock, stock.id == manual.baseline.stockID, stock.digest == manual.baseline.stockDigest {
                    let newLevel = min(max(manual.baseline.aim.level - shift, -32), 32)
                    manual.baseline.aim.level = newLevel
                    let oldBase = manual.baseline.baseRender
                    var baseSettings = manual.baseline.controls.settings(for: stock, aim: manual.baseline.aim)
                    if let recorded = oldBase.tone, baseSettings.tone.isActive { baseSettings.tone.version = recorded.version }
                    if let recorded = oldBase.autoPresence {
                        baseSettings.autoPresence = AutoPresence(presence: recorded.presence, referenceStops: newLevel)
                    }
                    baseSettings.grain = OutputSettings.Grain(rawValue: oldBase.grain)?.amount ?? 0
                    baseSettings.grainSeed = frame.grainSeed
                    baseSettings.halation = oldBase.halation == "on"
                    baseSettings.halationAmount = oldBase.halationAmount ?? 1
                    baseSettings.sharpen = oldBase.sharpen == "on"
                    let grainChoice = OutputSettings.Grain(rawValue: oldBase.grain) ?? .off
                    manual.baseline.baseRender = Recipe.Render(settings: baseSettings, grain: grainChoice)

                    let recipeControls = recipe.frame.applied(to: recipe.roll)
                    var renderSettings = recipeControls == manual.baseline.controls ? baseSettings
                        : recipeControls.settings(for: stock, aim: manual.baseline.aim)
                    if let recorded = recipe.render.tone, renderSettings.tone.isActive { renderSettings.tone.version = recorded.version }
                    if let recorded = recipe.render.autoPresence {
                        renderSettings.autoPresence = AutoPresence(presence: recorded.presence, referenceStops: newLevel)
                    }
                    let renderGrain = OutputSettings.Grain(rawValue: recipe.render.grain) ?? .off
                    renderSettings.grain = renderGrain.amount
                    renderSettings.grainSeed = frame.grainSeed
                    renderSettings.halation = recipe.render.halation == "on"
                    renderSettings.halationAmount = recipe.render.halationAmount ?? 1
                    renderSettings.sharpen = recipe.render.sharpen == "on"
                    renderSettings.outputGamut = OutputGamut(version: recipe.render.outputGamut) ?? .clip
                    recipe.render = Recipe.Render(settings: renderSettings, grain: renderGrain)
                }
                recipe.manual = manual
                recipe.render.manual = try ManualRenderSettings(adjustments: manual.adjustments,
                                                                referenceStops: manual.baseline.aim.level,
                                                                version: manual.curveVersion)
            }
        } else if let manual = recipe.render.manual {
            // A render without an edit holds no removal; this keeps it so.
            let adjustments = keepsRemovals ? manual.adjustments : manual.adjustments.withoutRemovals
            recipe.render.manual = try ManualRenderSettings(adjustments: adjustments,
                                                            referenceStops: manual.referenceStops, version: manual.version)
        }
        recipe.render.grainSeed = recipe.render.grainSeed.map { _ in frame.grainSeed }
        recipe.version = max(recipe.version, recipe.requiredVersion)
        return PreparedRecipe(recipe: recipe, clearedActiveEdit: hadVerifiedActiveEdit && recipe.manual == nil,
                              priorRevision: priorRevision)
    }

    /// Any existing file in `folder` that would collide with a new merge document at `url` or share its sidecars:
    /// the document itself, a same-stem RAW file (in any case), or any of its companion sidecars.
    private static func existingNameClash(for url: URL, in folder: URL) -> String? {
        if FileManager.default.fileExists(atPath: url.path) { return url.lastPathComponent }
        if let counterpart = FrameFiles.sameStemCounterpart(of: url, in: folder) { return counterpart.lastPathComponent }
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let byLower = Dictionary(entries.map { ($0.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        for file in [url] + FrameFiles.companions(of: url) {
            if let existing = byLower[file.lastPathComponent.lowercased()] { return existing }
        }
        return nil
    }

    private static func baseChanged(_ plan: MergePlanner.Plan) -> Bool {
        guard let old = plan.editing?.merge?.document else { return false }
        return old.baseMember.fileName.lowercased() != plan.document.baseMember.fileName.lowercased()
    }

    private static func baseExposureShift(_ plan: MergePlanner.Plan) -> Float? {
        guard let old = plan.editing?.merge?.document, baseChanged(plan) else { return nil }
        let oldBase = old.baseMember.fileName.lowercased()
        guard let member = plan.document.members.first(where: { $0.fileName.lowercased() == oldBase }),
              member.exposureStops.isFinite, member.exposureStops != 0 else { return nil }
        return Float(member.exposureStops)
    }

    /// The seeds the merged frame's masks read, into the library from the source packs where the library lacks them, as
    /// Paste does, so its recipe names none that is nowhere.
    private static func importSeeds(_ recipe: Recipe, from sources: [URL], library: URL, frame: String) throws {
        let refs = RecipeWriter.rasterRefs(of: recipe)
        guard !refs.isEmpty else { return }
        let store = MaskRasterStore(library: library)
        var missing = store.missing(refs)
        for source in sources where !missing.isEmpty {
            _ = try? store.importPack(from: RecipeStore.masksBesideRaw(source), wanted: Set(missing.map(\.id)))
            missing = store.missing(missing)
        }
        if let lost = missing.first {
            throw Failure.recipe(frame: frame, reason: RecipeWriter.Failure.missingRaster(lost.id).localizedDescription)
        }
    }

    /// The removal patches the merged frame reads, into the library from the source packs where the library lacks them.
    private static func importPatches(_ recipe: Recipe, from sources: [URL], library: URL, frame: String) throws {
        let refs = RecipeWriter.patchRefs(of: recipe)
        guard !refs.isEmpty else { return }
        let store = PatchStore(library: library)
        var missing = store.missing(refs)
        for source in sources where !missing.isEmpty {
            _ = try? store.importPack(from: RecipeStore.patchesBesideRaw(source), wanted: Set(missing.map(\.id)))
            missing = store.missing(missing)
        }
        if let lost = missing.first {
            throw Failure.recipe(frame: frame, reason: RecipeWriter.Failure.missingPatch(lost.id).localizedDescription)
        }
    }

    private static func flagEntry(of frame: Frame?, in flags: Flags) -> FlagRecord.Entry? {
        guard let frame, let record = flags.store.record(for: flags.roll) else { return nil }
        let entry = FlagRecord.Entry(frame, byteCount: RecipeStore.byteCount(of: frame.url))
        return record.frames.first { $0.matches(entry) }
    }

    private static func addFlag(_ frame: Frame, documentSize: Int, to flags: Flags) {
        var record = flags.store.record(for: flags.roll) ?? FlagRecord(frames: [])
        let entry = FlagRecord.Entry(frame, byteCount: documentSize)
        guard !record.frames.contains(where: { $0.matches(entry) }) else { return }
        record = FlagRecord(frames: record.frames + [entry])
        _ = try? flags.store.save(record, for: flags.roll)
    }
}

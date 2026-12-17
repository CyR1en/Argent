import ArgentCore
import CryptoKit
import Foundation

public enum MergeWriter {
    public struct Written: Sendable {
        public var frame: Frame
        public var recipe: Recipe?
        public var isFlagged: Bool
    }

    public struct Flags: Sendable {
        public var store: FlagStore
        public var roll: URL

        public init(store: FlagStore, roll: URL) {
            self.store = store
            self.roll = roll
        }
    }

    public enum Failure: Error, Equatable, CustomStringConvertible, LocalizedError {
        case exists(String)
        case documentChanged(String)
        case memberChanged(frame: String, member: String)
        case folderNotWritable(String)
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

    public static func write(_ plan: MergePlanner.Plan, baseRecipe: Recipe? = nil, stock: Stock? = nil,
                             library: URL = RecipeStore.defaultLibrary,
                             recipeWriter: RecipeWriter = .shared, digests: SourceDigests = .shared,
                             flags: Flags? = nil) async throws -> Written {
        let frame = plan.frame, url = plan.documentURL, name = frame.name
        let folder = url.deletingLastPathComponent()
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
        var clearedActiveEdit: Bool
        var priorRevision: UInt64
    }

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
            source = checked.recipe
            hadVerifiedActiveEdit = false
            priorRevision = 0
        } else {
            source = nil
            hadVerifiedActiveEdit = false
            priorRevision = 0
        }
        guard var recipe = source else { return nil }
        if plan.editing == nil { recipe.render.outputGamut = OutputGamut.currentVersion }
        recipe.raw = Recipe.Raw(fileName: plan.documentURL.lastPathComponent, byteCount: documentSize,
                                captureDate: frame.info.captureDate, sha256: sha256)
        recipe.frame.sceneColorMatch = nil
        recipe.analysis = nil
        recipe.printLevel = nil
        recipe.printCast = nil
        recipe.develops = []
        if plan.editing == nil {
            recipe.heldManual = nil
            recipe.editLineage = nil
        }
        recipe.editRevision = nil
        recipe.editDate = nil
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
            let adjustments = keepsRemovals ? manual.adjustments : manual.adjustments.withoutRemovals
            recipe.render.manual = try ManualRenderSettings(adjustments: adjustments,
                                                            referenceStops: manual.referenceStops, version: manual.version)
        }
        recipe.render.grainSeed = recipe.render.grainSeed.map { _ in frame.grainSeed }
        recipe.version = max(recipe.version, recipe.requiredVersion)
        return PreparedRecipe(recipe: recipe, clearedActiveEdit: hadVerifiedActiveEdit && recipe.manual == nil,
                              priorRevision: priorRevision)
    }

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

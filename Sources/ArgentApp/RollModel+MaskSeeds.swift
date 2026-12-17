import AppKit
import ArgentCore
import ArgentRoll
import Foundation
import os

extension RollModel {
    private static let seedLog = Logger(subsystem: "camera.argent.Argent", category: "masks")

    var maskSeedStore: MaskRasterStore { MaskRasterStore(library: recipeLibrary) }

    func storeMaskSeed(_ raster: MaskRaster) async throws -> RasterRef {
        let store = maskSeedStore
        let ref = try await Task.detached(priority: .userInitiated) { try store.store(raster) }.value
        for (url, damaged) in maskSeedDamage where damaged.contains(ref.id) {
            let left = damaged.subtracting([ref.id])
            maskSeedDamage[url] = left.isEmpty ? nil : left
        }
        return ref
    }

    func maskSeedIssue(for frame: Frame) -> String? {
        guard let edit = manualEdits[frame.url] else { return nil }
        let damaged = maskSeedDamage[frame.url] ?? [], store = maskSeedStore
        for mask in edit.adjustments.masks.masks {
            for component in mask.components {
                if case .brush(let paint) = component.shape {
                    for raster in paint.strokes.compactMap(\.measured?.raster) {
                        if damaged.contains(raster.id) { return Self.strokeIssue(damaged: true) }
                        if !store.contains(raster.id) { return Self.strokeIssue(damaged: false) }
                    }
                }
                guard case .smart(let selection) = component.shape, let raster = selection.raster else { continue }
                if damaged.contains(raster.id) { return Self.seedIssue(selection.kind, damaged: true) }
                if !store.contains(raster.id) { return Self.seedIssue(selection.kind, damaged: false) }
            }
        }
        return nil
    }

    static func strokeIssue(damaged: Bool) -> String {
        let stops = damaged ? "this frame cannot be developed" : "this frame’s changes cannot be saved or developed"
        return "A Follow edges stroke’s shape is \(damaged ? "damaged" : "missing"), so \(stops). Undo the stroke or remove its mask."
    }

    static func seedIssue(_ kind: SmartKind, damaged: Bool) -> String {
        let name = kind.rawValue.capitalized
        let stops = damaged ? "this frame cannot be developed" : "this frame’s changes cannot be saved or developed"
        return "A \(name) mask’s selection is \(damaged ? "damaged" : "missing"), so \(stops). Remove the mask or select the \(kind.rawValue) again."
    }

    @discardableResult
    func verifyMaskSeeds(for frame: Frame) -> Task<Void, Never>? {
        let url = frame.url
        let refs = (manualEdits[url]?.adjustments.masks.rasters ?? []) + (heldManualEdits[url]?.adjustments.masks.rasters ?? [])
        guard !refs.isEmpty else {
            maskSeedDamage[url] = nil
            return nil
        }
        let store = maskSeedStore, generation = manualGeneration
        return Task {
            let damaged = await Task.detached(priority: .utility) { () -> Set<RasterID> in
                var found = Set<RasterID>()
                for ref in refs where store.contains(ref.id) {
                    if case MaskRasterStore.Failure.damaged? = Result(catching: { try store.load(ref) }).failure { found.insert(ref.id) }
                }
                return found
            }.value
            guard generation == manualGeneration else { return }
            maskSeedDamage[url] = damaged.isEmpty ? nil : damaged
        }
    }

    @discardableResult
    func sweepMaskSeeds(now: Date = Date()) async -> MaskRasterStore.Sweep {
        let edits = Array(manualEdits.values) + Array(heldManualEdits.values)
        let keeping = undoSeeds.union(edits.flatMap(\.adjustments.masks.rasters).map(\.id))
        let library = recipeLibrary
        let sweep = await Task.detached(priority: .utility) { MaskRasterStore.sweep(library: library, keeping: keeping, now: now) }.value
        if let skipped = sweep.skipped {
            Self.seedLog.error("masks' seeds not swept: \(skipped, privacy: .public)")
        } else if !sweep.removed.isEmpty {
            Self.seedLog.info("masks' seeds swept: \(sweep.removed.count) files no edit names")
        }
        return sweep
    }
}

struct UnsavableAdjustments: Equatable {
    enum Answer { case cancel, proceed }

    var frames: Int
    var proceed: String
    var removals = false

    var message: String {
        if removals {
            return frames == 1
                ? "1 frame’s adjustments cannot be saved: a removal’s pixels are missing. Delete the removal, or put its .argentpatches "
                    + "pack back beside the RAW."
                : "\(frames) frames’ adjustments cannot be saved: their masks’ seeds or their removals’ pixels are missing. Remove them, or "
                    + "put their .argentmasks and .argentpatches packs back beside the RAWs."
        }
        return frames == 1
            ? "1 frame’s adjustments cannot be saved: a mask’s seed is missing. Remove the mask, or put its .argentmasks pack back beside the RAW."
            : "\(frames) frames’ adjustments cannot be saved: their masks’ seeds are missing. Remove the masks, or put their .argentmasks "
                + "packs back beside the RAWs."
    }

    @MainActor static func alert(_ unsavable: UnsavableAdjustments) -> Answer {
        if ProcessInfo.isRunningTests {
            fatalError("A test reached the unsavable adjustments alert: give the model its own askAboutUnsavableAdjustments")
        }
        let alert = NSAlert()
        alert.messageText = "Adjustments cannot be saved"
        alert.informativeText = unsavable.message
        // First, so Return and Escape both keep the app open.
        alert.addButton(withTitle: "Cancel")
        let proceed = alert.addButton(withTitle: unsavable.proceed)
        proceed.hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn ? .proceed : .cancel
    }
}

private extension Result {
    var failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}

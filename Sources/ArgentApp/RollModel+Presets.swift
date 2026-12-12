import AppKit
import ArgentCore
import ArgentRoll
import Foundation
import UniformTypeIdentifiers

extension UTType {
    static let argentPreset = UTType(exportedAs: "camera.argent.preset", conformingTo: .json)
}

extension UserPreset {
    var tagTint: Stock.CanisterColor? {
        guard let rgb = canisterColor, rgb.count == 3 else { return nil }
        return .init(red: rgb[0], green: rgb[1], blue: rgb[2])
    }
}

enum PresetPresentation: Identifiable {
    case save(Frame)
    case library([Frame], selection: UUID?, managing: Bool)
    case builder(StockBuilderPresentation)

    var id: String {
        switch self {
        case .save: "save"
        case .library: "library"
        case .builder(let presentation): presentation.id.uuidString
        }
    }
}

extension RollModel {
    var canApplyLookPreset: Bool {
        !isScanning && !isQuitting && !isRestoringManual && frameMove == nil
    }

    var canShowPresetLibrary: Bool { !isSheetShown && !isQuitting }

    var presetTargetFrames: [Frame] {
        let page = workspacePage
        return page == .roll || page == .develop ? selectedFrames : []
    }

    func reloadLookPresets() {
        if let result = try? presetStore.loadAll() { lookPresets = result.presets }
    }

    /// The shelf can open with whatever is already in memory. Don't stall its animation on file reads,
    /// or overwrite a save, import or deletion that happened while the library was being read.
    func refreshShelfPresets(load: @escaping @Sendable (PresetStore) async throws -> [UserPreset] = { try $0.loadAll().presets }) async {
        guard !Task.isCancelled else { return }
        // Reopening joins the read that dismissal left running. Even the new caller must compare
        // against the library as it was when that read began.
        let previous = lookPresets
        let pending = shelfPresetLoad ?? (previous: previous, task: Task.detached(priority: .utility) { [weak self, presetStore] in
            let before = presetStore.directoryStamp
            let first = try? await load(presetStore)
            guard presetStore.directoryStamp != before else { return first }
            // The listing missed an external edit. Share one follow-up read too, unless an
            // edit in this window has already replaced the library. Never publish a torn scan.
            guard await self?.lookPresets == previous else { return nil }
            let retry = presetStore.directoryStamp
            let refreshed = try? await load(presetStore)
            return presetStore.directoryStamp == retry ? refreshed : nil
        })
        shelfPresetLoad = pending
        let update = await pending.task.value
        if shelfPresetLoad?.task == pending.task { shelfPresetLoad = nil }
        guard !Task.isCancelled, let update, update != pending.previous, lookPresets == pending.previous else { return }
        lookPresets = update
    }

    func isPresetFile(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == PresetStore.fileExtension
    }

    @discardableResult
    func openPresets(_ urls: [URL]) -> Bool {
        guard !isQuitting, !urls.isEmpty else { return false }
        var firstImportedID: UUID?
        var failures: [String] = []
        for url in urls {
            do {
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                let preset = try presetStore.importPreset(from: url)
                firstImportedID = firstImportedID ?? preset.id
            } catch {
                failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        if let firstImportedID {
            reloadLookPresets()
            if stockImportSource != nil {
                presetSelectionAfterStockImport = firstImportedID
            } else {
                showPresetLibrary(for: presetTargetFrames, selecting: firstImportedID)
            }
        }
        let failure = failures.isEmpty ? nil : "Could not import presets:\n" + failures.joined(separator: "\n")
        if case .library = presetPresentation {
            presetDocumentImportError = failure
        } else if let failure {
            if stockImportSource != nil { presetDocumentImportError = failure }
            else { message = failure }
        }
        return true
    }

    func showPresetsAfterStockImport() {
        guard let selection = presetSelectionAfterStockImport else { return }
        presetSelectionAfterStockImport = nil
        let failure = presetDocumentImportError
        showPresetLibrary(for: presetTargetFrames, selecting: selection)
        presetDocumentImportError = failure
    }

    func choosePresetImport() {
        guard canShowPresetLibrary else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.argentPreset]
        panel.allowsMultipleSelection = true
        panel.begin { response in
            guard response == .OK else { return }
            self.openPresets(panel.urls)
        }
    }

    func choosePresetExport(_ preset: UserPreset, onError: (@MainActor (Error) -> Void)? = nil) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.argentPreset]
        panel.nameFieldStringValue = preset.name.replacingOccurrences(of: "/", with: "-") + "." + PresetStore.fileExtension
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            do {
                try self.presetStore.exportPreset(id: preset.id, to: url)
            } catch {
                if let onError { onError(error) }
                else { self.message = "Could not export the preset: \(error.localizedDescription)" }
            }
        }
    }

    func canSavePreset(from frame: Frame) -> Bool {
        canApplyLookPreset && manualLoaded.contains(frame.url)
            && heldManualEdits[frame.url] == nil && manualErrors[frame.url] == nil && manualPreparationErrors[frame.url] == nil
    }

    func showSavePreset(from frame: Frame) {
        guard !isSheetShown, canSavePreset(from: frame) else { return }
        presetPresentation = .save(frame)
    }

    func showPresetLibrary(for frames: [Frame], selecting id: UUID? = nil, managing: Bool = false) {
        guard canShowPresetLibrary else { return }
        presetDocumentImportError = nil
        presetPresentation = .library(frames, selection: id, managing: managing)
    }

    func makePreset(from frame: Frame, name: String, includedParts: PresetParts, canisterColor: [Float]? = nil) -> UserPreset {
        let own = frameControls(frame), controls = controls(for: frame)
        return UserPreset(name: name, canisterColor: canisterColor, includedParts: includedParts,
                          baseStockID: own.stock ?? missingRollStockID ?? stock(for: frame)?.id,
                          ratedAt: controls.ratedAt, labBalance: controls.labBalance, grain: grain(for: frame),
                          halation: halation(for: frame), monochromeFilter: controls.monochromeFilter ?? MonochromeFilter.none,
                          paperGrade: controls.paperGrade ?? .normal,
                          origin: startingPoint(for: frame), adjustments: manualAdjustments(for: frame))
    }

    func presetUnavailableReason(_ preset: UserPreset) -> String? {
        if preset.includedParts.contains(.stock), let id = preset.baseStockID,
           !installedStocks.contains(where: { $0.id == id }) {
            return "The preset’s base stock “\(id)” is not installed."
        }
        return nil
    }

    @discardableResult
    func applyPreset(_ preset: UserPreset, to frame: Frame) -> Task<PasteReport?, Never>? {
        applyPreset(preset, to: [frame], batch: false)
    }

    @discardableResult
    func applyPresetToRoll(_ preset: UserPreset) -> Task<PasteReport?, Never>? {
        applyPreset(preset, to: roll?.frames ?? [], batch: true)
    }

    @discardableResult
    func applyPreset(_ preset: UserPreset, to frames: [Frame], batch: Bool) -> Task<PasteReport?, Never>? {
        if let reason = presetUnavailableReason(preset) {
            showClipboardNotice(ClipboardNotice(kind: .failed, text: "Could not apply preset", details: [reason]))
            return nil
        }
        stockPreview = nil
        let included = preset.includedParts
        var parts: AdjustmentParts = []
        if included.contains(.light) { parts.formUnion([.light, .balance]) }
        if included.contains(.presence) { parts.insert(.presence) }
        if included.contains(.curves) { parts.insert(.curve) }
        if included.contains(.stock) { parts.insert(.stock) }
        if included.contains(.filmControls) { parts.formUnion([.frameControls, .filmSettings]) }
        let clipboard = AdjustmentsClipboard(source: URL(fileURLWithPath: "/"), sourceName: preset.name,
                                             origin: preset.origin ?? .auto, adjustments: preset.adjustments, maskNotes: .none,
                                             frameControls: FrameControls(ratedAt: preset.ratedAt, labBalance: preset.labBalance,
                                                                          stock: preset.baseStockID, grain: preset.grain,
                                                                          halation: preset.halation, monochromeFilter: preset.monochromeFilter,
                                                                          paperGrade: preset.paperGrade))
        return paste(clipboard, parts: parts, to: frames, batch: batch, includingEmptyParts: true)
    }
}

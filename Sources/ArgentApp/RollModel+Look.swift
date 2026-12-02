import ArgentRoll
import CryptoKit
import Foundation

struct RollLook: Codable, Equatable, Sendable {
    var stockID: String?
    var stockDisplayName: String?
    var controls: RollControls
}

struct SavedRollLook: Codable, Sendable {
    let look: RollLook
    let editedAt: Date
    let editRevision: UInt64

    static func file(for folder: URL, library: URL) -> URL {
        let url = URL(fileURLWithPath: folder.path, isDirectory: true)
        let values = try? url.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeURLForRemountingKey,
                                                        .fileIdentifierKey, .creationDateKey])
        let remote = values?.volumeURLForRemounting.flatMap { url in
            var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
            parts?.user = nil
            parts?.password = nil
            return parts?.string
        }
        let volume = values?.volumeUUIDString ?? remote
        let identity = if let volume, let id = values?.fileIdentifier, id != 0 {
            "\(volume)|\(id)"
        } else {
            "\(folder.canonicalPath)|\(values?.fileIdentifier ?? 0)"
        }
        let birth = values?.creationDate?.timeIntervalSinceReferenceDate ?? 0
        let key = SHA256.hash(data: Data("\(identity)|\(birth)".utf8)).map { String(format: "%02x", $0) }.joined()
        return library.appendingPathComponent("Roll Looks/v1", isDirectory: true)
            .appendingPathComponent(key).appendingPathExtension("json")
    }

    static func read(from url: URL) -> Self? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }

    // An older Argent can save through frame recipes while the standalone look is on disk.
    func isSuperseded(by restored: RestoredRoll, recipes: some Sequence<Recipe>) -> Bool {
        guard let controls = restored.controls, let stockID = restored.stockID,
              controls != look.controls || stockID != look.stockID else { return false }
        return recipes.contains { recipe in
            let savedStock = recipe.frame.stock == nil ? recipe.stock.id : recipe.rollStock ?? recipe.stock.id
            guard savedStock == stockID, recipe.roll == controls else { return false }
            if let revision = recipe.editRevision { return revision > editRevision }
            return (recipe.editDate ?? recipe.develops.last?.date ?? .distantPast) > editedAt
        }
    }
}

enum RollLookError: Error {
    case rollChanged
    case stockMissing(String)
}

enum RollLookResult: Equatable {
    case unchanged
    case saved
    case saveFailed(String)
}

struct RollLookSaveError: LocalizedError {
    let reason: String
    var errorDescription: String? { "Could not save the roll's look: \(reason)" }
}

extension RollModel {
    var rollLook: RollLook {
        let stock = currentStock
        return RollLook(stockID: missingRollStockID ?? stock?.id,
                        stockDisplayName: missingRollStockID == nil ? stock?.displayName : missingRollStockName,
                        controls: controls)
    }

    @discardableResult
    func setRollLook(for folder: URL, stockID: String? = nil, controls: RollControls? = nil,
                     actionName: String = "Roll Look") throws -> RollLookResult {
        guard canChangeRollLook(for: folder) else { throw RollLookError.rollChanged }
        let before = rollLook
        var after = before
        if let stockID {
            guard let stock = installedStocks.first(where: { $0.id == stockID }) else {
                throw RollLookError.stockMissing(stockID)
            }
            after.stockID = stock.id
            after.stockDisplayName = stock.displayName
        }
        if let controls { after.controls = controls }
        guard before != after else {
            _ = retryPendingRollLook()
            return .unchanged
        }
        let result = writeRollLook(after)
        let generation = manualGeneration
        registerLookUndo(actionName, before: before, after: after) { model, look in
            guard model.manualGeneration == generation, model.canChangeRollLook(for: folder) else { return false }
            _ = model.writeRollLook(look)
            return true
        }
        return result
    }

    func setRollControlsFromUI(_ value: RollControls, for folder: URL) {
        let before = controls
        let fields = [
            (value.ratedAt != before.ratedAt, "Rated at"),
            (value.labBalance != before.labBalance, "Lab balance"),
            (value.monochromeFilter != before.monochromeFilter, "Lens filter"),
            (value.paperGrade != before.paperGrade, "Paper grade"),
        ].filter(\.0)
        let actionName = fields.count == 1 ? fields[0].1 : "Roll Look"
        _ = try? setRollLook(for: folder, controls: value, actionName: actionName)
    }

    @discardableResult
    func setFrameLook(for frame: Frame, stockID: String?) -> Bool {
        if let stockID, !installedStocks.contains(where: { $0.id == stockID }) { return false }
        var own = frameControls(frame)
        own.setStock(stockID, roll: missingRollStockID ?? currentStock?.id)
        return setFrameLook(own.stock, for: frame, at: \.stock, actionName: "Stock")
    }

    @discardableResult
    func setFrameLook<Value: Equatable & Sendable>(_ value: Value, for frame: Frame,
                                                   at field: WritableKeyPath<FrameControls, Value> & Sendable,
                                                   actionName: String) -> Bool {
        if let roll, !roll.frames.contains(where: { $0.url == frame.url }) { return false }
        let url = frame.url, generation = manualGeneration
        var own = frameControls(frame)
        let before = own[keyPath: field]
        guard before != value else { return false }
        own[keyPath: field] = value
        setRestoredFrameControls(own, url: url)
        registerLookUndo(actionName, before: before, after: value) { model, value in
            guard model.manualGeneration == generation, model.frameMove == nil, !model.isScanning,
                  let frame = model.roll?.frames.first(where: { $0.url == url }) else { return false }
            if model.halationAdjusting == .frame(url), field == \FrameControls.halation || field == \FrameControls.self {
                model.suspendHalationAdjusting(writing: false)
            }
            var own = model.frameControls(frame)
            own[keyPath: field] = value
            model.setRestoredFrameControls(own, url: url)
            return true
        }
        return true
    }

    func setRollHalation(_ value: Int) {
        let before = output.halation
        guard before != value else { return }
        output.halation = value
        let generation = manualGeneration
        registerLookUndo("Halation", before: before, after: value) { model, value in
            guard model.manualGeneration == generation, model.frameMove == nil, !model.isScanning else { return false }
            if model.halationAdjusting == .roll { model.suspendHalationAdjusting(writing: false) }
            model.output.halation = value
            return true
        }
    }

    private func registerLookUndo<Value: Sendable>(_ actionName: String, before: Value, after: Value,
                                                    restoring: Bool = false,
                                                    apply: @escaping @MainActor @Sendable (RollModel, Value) -> Bool) {
        guard let undo = manualUndoManager, undo.isUndoRegistrationEnabled else { return }
        let inUndoOrRedo = undo.isUndoing || undo.isRedoing
        guard restoring || !inUndoOrRedo else { return }
        let byEvent = undo.groupsByEvent
        let needsGroup = undo.groupingLevel == 0 && !inUndoOrRedo
        if needsGroup {
            undo.groupsByEvent = false
            undo.beginUndoGrouping()
        }
        undo.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated {
                if apply(target, before) {
                    target.registerLookUndo(actionName, before: after, after: before, restoring: true, apply: apply)
                }
            }
        }
        if !inUndoOrRedo { undo.setActionName(actionName) }
        if needsGroup {
            undo.endUndoGrouping()
            undo.groupsByEvent = byEvent
        }
    }
}

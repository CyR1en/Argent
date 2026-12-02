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

/// One undo entry can exist before its starting values have been restored.
@MainActor
final class DeferredLookEdit {
    enum Phase { case finishRestore, undo, redo }
    typealias Replay = @MainActor (RollModel, Phase) -> Bool
    private var prepare: (@MainActor (RollModel) -> Replay?)?
    private var replay: Replay?
    private var wantsChange = true
    private let actionName: String
    private weak var undo: UndoManager?

    init(_ actionName: String, undo: UndoManager?, prepare: @escaping @MainActor (RollModel) -> Replay?) {
        self.actionName = actionName
        self.undo = undo
        self.prepare = prepare
    }

    func resolve(in model: RollModel, phase: Phase = .finishRestore) {
        // An edit undone while waiting takes its starting values when it is redone.
        guard wantsChange, let prepare else { return }
        self.prepare = nil
        replay = prepare(model)
        if let replay {
            _ = replay(model, phase)
        } else if phase == .finishRestore {
            removeUndo()
        }
    }

    func removeUndo() { undo?.removeAllActions(withTarget: self) }

    func register(in model: RollModel) {
        guard let undo, undo.isUndoRegistrationEnabled else { return }
        undo.registerLookAction(named: actionName) {
            undo.registerUndo(withTarget: self) { [weak model] edit in
                MainActor.assumeIsolated {
                    guard let model, !model.isScanning, model.frameMove == nil else { return }
                    let wantsChange = !edit.wantsChange
                    if let replay = edit.replay, !replay(model, wantsChange ? .redo : .undo) { return }
                    edit.wantsChange = wantsChange
                    if wantsChange && !model.isRestoringManual && edit.replay == nil {
                        edit.resolve(in: model, phase: .redo)
                        guard edit.replay != nil else { return }
                    }
                    edit.register(in: model)
                }
            }
        }
    }
}

@MainActor
private extension UndoManager {
    func registerLookAction(named actionName: String, _ register: () -> Void) {
        let inUndoOrRedo = isUndoing || isRedoing
        let byEvent = groupsByEvent
        let needsGroup = groupingLevel == 0 && !inUndoOrRedo
        if needsGroup {
            groupsByEvent = false
            beginUndoGrouping()
        }
        register()
        if !inUndoOrRedo { setActionName(actionName) }
        if needsGroup {
            endUndoGrouping()
            groupsByEvent = byEvent
        }
    }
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
        guard !isRestoringManual, canChangeRollLook(for: folder) else { throw RollLookError.rollChanged }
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

    func selectRollStock(_ id: String, displayName: String, for folder: URL) {
        guard canChangeRollLook(for: folder) else { return }
        if holdRollLookEdit("Stock", for: folder, changing: { look in
            look.stockID = id
            look.stockDisplayName = displayName
        }) { return }
        _ = try? setRollLook(for: folder, stockID: id, actionName: "Stock")
    }

    func setRollControlsFromUI(_ value: RollControls, for folder: URL) {
        guard canChangeRollLook(for: folder) else { return }
        let before = controls
        let fields = [
            (value.ratedAt != before.ratedAt, "Rated at"),
            (value.labBalance != before.labBalance, "Lab balance"),
            (value.monochromeFilter != before.monochromeFilter, "Lens filter"),
            (value.paperGrade != before.paperGrade, "Paper grade"),
        ].filter(\.0)
        let actionName = fields.count == 1 ? fields[0].1 : "Roll Look"
        if fields.isEmpty == false, holdRollLookEdit(actionName, for: folder, changing: { look in
            if before.ratedAt != value.ratedAt { look.controls.ratedAt = value.ratedAt }
            if before.labBalance != value.labBalance { look.controls.labBalance = value.labBalance }
            if before.monochromeFilter != value.monochromeFilter { look.controls.monochromeFilter = value.monochromeFilter }
            if before.paperGrade != value.paperGrade { look.controls.paperGrade = value.paperGrade }
        }) { return }
        _ = try? setRollLook(for: folder, controls: value, actionName: actionName)
    }

    private func holdRollLookEdit(_ actionName: String, for folder: URL,
                                  changing: @escaping @MainActor (inout RollLook) -> Void) -> Bool {
        holdLookEdit(actionName, values: { model in
            let before = model.rollLook
            var after = before
            changing(&after)
            return (before, after)
        }) { model, look, _ in
            guard model.roll?.folder == folder, model.frameMove == nil else { return false }
            _ = model.writeRollLook(look)
            return true
        }
    }

    private func holdLookEdit<Value: Equatable & Sendable>(_ actionName: String,
                                                values: @escaping @MainActor (RollModel) -> (Value, Value)?,
                                                apply: @escaping @MainActor (RollModel, Value, DeferredLookEdit.Phase) -> Bool) -> Bool {
        guard isRestoringManual else { return false }
        let generation = manualGeneration
        let edit = DeferredLookEdit(actionName, undo: manualUndoManager) { model in
            guard model.manualGeneration == generation,
                  let (before, after) = values(model), before != after else { return nil }
            return { model, phase in
                guard model.manualGeneration == generation else { return false }
                return apply(model, phase == .undo ? before : after, phase)
            }
        }
        deferredLookEdits.append(edit)
        edit.register(in: self)
        return true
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
        if holdLookEdit(actionName, values: { model in (model.frameControls(frame)[keyPath: field], value) },
                        apply: { model, value, phase in
            model.replayFrameLook(value, at: field, url: url, finishingRestore: phase == .finishRestore)
        }) {
            return true
        }
        var own = frameControls(frame)
        let before = own[keyPath: field]
        guard before != value else { return false }
        own[keyPath: field] = value
        setRestoredFrameControls(own, url: url)
        registerLookUndo(actionName, before: before, after: value) { model, value in
            guard model.manualGeneration == generation else { return false }
            return model.replayFrameLook(value, at: field, url: url)
        }
        return true
    }

    private func replayFrameLook<Value>(_ value: Value, at field: WritableKeyPath<FrameControls, Value>,
                                        url: URL, finishingRestore: Bool = false) -> Bool {
        guard frameMove == nil, finishingRestore || !isScanning,
              let frame = roll?.frames.first(where: { $0.url == url }) else { return false }
        if !finishingRestore, halationAdjusting == .frame(url), field == \FrameControls.halation || field == \FrameControls.self {
            suspendHalationAdjusting(writing: false)
        }
        var own = frameControls(frame)
        own[keyPath: field] = value
        setRestoredFrameControls(own, url: url)
        if isScanning, manualLoaded.contains(url) { saveManualFrame(frame) }
        return true
    }

    func setRollHalation(_ value: Int) {
        if holdLookEdit("Halation", values: { model in (model.output.halation, value) }, apply: { model, value, phase in
            if phase != .finishRestore, model.halationAdjusting == .roll { model.suspendHalationAdjusting(writing: false) }
            model.output.halation = value
            return true
        }) { return }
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
        guard restoring || !(undo.isUndoing || undo.isRedoing) else { return }
        undo.registerLookAction(named: actionName) {
            undo.registerUndo(withTarget: self) { target in
                MainActor.assumeIsolated {
                    if apply(target, before) {
                        target.registerLookUndo(actionName, before: after, after: before, restoring: true, apply: apply)
                    }
                }
            }
        }
    }
}

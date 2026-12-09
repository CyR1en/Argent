import ArgentRoll
import CryptoKit
import Foundation

struct RollLook: Codable, Equatable, Sendable {
    var stockID: String?
    var stockDisplayName: String?
    var controls: RollControls

    struct Fields: OptionSet, Sendable {
        let rawValue: UInt8
        static let stock = Self(rawValue: 1 << 0)
        static let ratedAt = Self(rawValue: 1 << 1)
        static let labBalance = Self(rawValue: 1 << 2)
        static let monochromeFilter = Self(rawValue: 1 << 3)
        static let paperGrade = Self(rawValue: 1 << 4)
        /// The roll's film look: its process, print medium, film format, capture light and emulsion optics, which a roll
        /// has and a frame never does.
        static let filmLook = Self(rawValue: 1 << 5)
        static let controls: Self = [.ratedAt, .labBalance, .monochromeFilter, .paperGrade, .filmLook]
    }

    func changedFields(from before: Self) -> Fields {
        var fields: Fields = []
        if stockID != before.stockID || stockDisplayName != before.stockDisplayName { fields.insert(.stock) }
        if controls.ratedAt != before.controls.ratedAt { fields.insert(.ratedAt) }
        if controls.labBalance != before.controls.labBalance { fields.insert(.labBalance) }
        if controls.monochromeFilter != before.controls.monochromeFilter { fields.insert(.monochromeFilter) }
        if controls.paperGrade != before.controls.paperGrade { fields.insert(.paperGrade) }
        if !controls.sameFilmLook(as: before.controls) { fields.insert(.filmLook) }
        return fields
    }

    mutating func take(_ fields: Fields, from look: Self) {
        if fields.contains(.stock) {
            stockID = look.stockID
            stockDisplayName = look.stockDisplayName
        }
        if fields.contains(.ratedAt) { controls.ratedAt = look.controls.ratedAt }
        if fields.contains(.labBalance) { controls.labBalance = look.controls.labBalance }
        if fields.contains(.monochromeFilter) { controls.monochromeFilter = look.controls.monochromeFilter }
        if fields.contains(.paperGrade) { controls.paperGrade = look.controls.paperGrade }
        if fields.contains(.filmLook) { controls.takeFilmLook(from: look.controls) }
    }
}

extension RollControls {
    /// Whether the two choose the same film look: process, print medium, film format, capture light and optics.
    func sameFilmLook(as other: Self) -> Bool {
        processID == other.processID && printMediumID == other.printMediumID && filmFormat == other.filmFormat
            && captureIlluminantID == other.captureIlluminantID && spatialOptics == other.spatialOptics
    }

    mutating func takeFilmLook(from other: Self) {
        processID = other.processID
        printMediumID = other.printMediumID
        filmFormat = other.filmFormat
        captureIlluminantID = other.captureIlluminantID
        spatialOptics = other.spatialOptics
    }
}

struct FrameLookFields: OptionSet, Sendable {
    let rawValue: UInt8
    static let stock = Self(rawValue: 1 << 0)
    static let ratedAt = Self(rawValue: 1 << 1)
    static let labBalance = Self(rawValue: 1 << 2)
    static let grain = Self(rawValue: 1 << 3)
    static let halation = Self(rawValue: 1 << 4)
    static let monochromeFilter = Self(rawValue: 1 << 5)
    static let paperGrade = Self(rawValue: 1 << 6)
    static let sceneColorMatch = Self(rawValue: 1 << 7)

    static func forField(_ field: PartialKeyPath<FrameControls>) -> Self {
        switch field {
        case \FrameControls.stock: .stock
        case \FrameControls.ratedAt: .ratedAt
        case \FrameControls.labBalance: .labBalance
        case \FrameControls.grain: .grain
        case \FrameControls.halation: .halation
        case \FrameControls.monochromeFilter: .monochromeFilter
        case \FrameControls.paperGrade: .paperGrade
        case \FrameControls.self: [.stock, .ratedAt, .labBalance, .grain, .halation, .monochromeFilter, .paperGrade, .sceneColorMatch]
        default: []
        }
    }
}

extension FrameControls {
    mutating func take(_ fields: FrameLookFields, from own: Self) {
        if fields.contains(.stock) { stock = own.stock }
        if fields.contains(.ratedAt) { ratedAt = own.ratedAt }
        if fields.contains(.labBalance) { labBalance = own.labBalance }
        if fields.contains(.grain) { grain = own.grain }
        if fields.contains(.halation) { halation = own.halation }
        if fields.contains(.monochromeFilter) { monochromeFilter = own.monochromeFilter }
        if fields.contains(.paperGrade) { paperGrade = own.paperGrade }
        if fields.contains(.sceneColorMatch) { sceneColorMatch = own.sceneColorMatch }
    }
}

/// An early Undo step shares the verified starting values once the journal has been read.
@MainActor final class RestoringFrameLook {
    var edited: FrameLookFields = []
    var verified: FrameControls?

    func record(_ fields: FrameLookFields) -> FrameLookFields {
        let first = fields.subtracting(edited)
        edited.formUnion(fields)
        return first
    }
}

struct SavedRollLook: Codable, Sendable {
    let look: RollLook
    let editRevision: UInt64

    static func file(for folder: URL, library: URL) -> URL {
        let url = URL(fileURLWithPath: folder.path, isDirectory: true)
        let values = try? url.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeURLForRemountingKey,
                                                        .fileIdentifierKey, .creationDateKey])
        return file(for: folder, library: library, resources: values)
    }

    static func file(for folder: URL, library: URL, resources values: URLResourceValues?) -> URL {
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
    case pendingRestore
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
                     actionName: String = "Roll Look", selecting: RollLook.Fields? = nil) throws -> RollLookResult {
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
        // A new stock keeps the roll's film look only where it offers it: an unknown process, print medium or capture
        // light goes back to the stock's own, a format it does not scale to 35 mm, and optics off where it has none. A
        // light it offers stays by id even where it is the new stock's native light, since a frame on a stock of its own
        // still renders the roll's light through that stock.
        if let stockID, stockID != before.stockID, let stock = installedStocks.first(where: { $0.id == stockID }) {
            after.controls = after.controls.offeredFilmLook(for: stock)
        }
        let changed = after.changedFields(from: before)
        var requested = selecting ?? (controls == nil ? [] : .controls)
        if stockID != nil { requested.insert(.stock) }
        let openingFields = recordRollLookEdit(changed.union(requested))
        let fields = changed.union(openingFields)
        guard !fields.isEmpty else { return retryPendingRollLook() }
        let result = writeRollLook(after)
        let generation = manualGeneration
        registerLookUndo(actionName, before: (look: before, undo: true), after: (look: after, undo: false)) { model, entry in
            guard model.manualGeneration == generation, model.canChangeRollLook(for: folder) else { return false }
            _ = model.recordRollLookEdit(openingFields, undoing: entry.undo)
            var values = entry.look
            if entry.undo, let base = model.rollLookUndoBase { values.take(openingFields, from: base) }
            var look = model.rollLook
            look.take(fields, from: values)
            if look != model.rollLook { _ = model.writeRollLook(look) }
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
            (!value.sameFilmLook(as: before), "Film options"),
        ].filter(\.0)
        let actionName = fields.count == 1 ? fields[0].1 : "Roll Look"
        _ = try? setRollLook(for: folder, controls: value, actionName: actionName, selecting: [])
    }

    func setRollRatedAt(_ value: RollControls.RatedAt) {
        setRollControl(value, at: \.ratedAt, field: .ratedAt, actionName: "Rated at")
    }

    func setRollLabBalance(_ value: RollControls.LabBalance) {
        setRollControl(value, at: \.labBalance, field: .labBalance, actionName: "Lab balance")
    }

    func setRollControl<Value>(_ value: Value, at keyPath: WritableKeyPath<RollControls, Value>,
                               field: RollLook.Fields, actionName: String) {
        var next = controls
        next[keyPath: keyPath] = value
        guard let folder = roll?.folder else {
            controls = next
            return
        }
        _ = try? setRollLook(for: folder, controls: next, actionName: actionName, selecting: field)
    }

    @discardableResult
    func setFrameLook(for frame: Frame, stockID: String?) -> Bool {
        if let stockID, !installedStocks.contains(where: { $0.id == stockID }) { return false }
        var own = frameControls(frame)
        own.setStock(stockID, roll: missingRollStockID ?? currentStock?.id)
        return setFrameLook(own.stock, for: frame, at: \.stock, actionName: "Stock", clearsSceneColorMatch: true)
    }

    @discardableResult
    func setFrameLook<Value: Equatable & Sendable>(_ value: Value, for frame: Frame,
                                                   at field: WritableKeyPath<FrameControls, Value> & Sendable,
                                                   actionName: String,
                                                   clearsSceneColorMatch: Bool = false) -> Bool {
        if let roll, !roll.frames.contains(where: { $0.url == frame.url }) { return false }
        let url = frame.url, generation = manualGeneration
        var own = frameControls(frame)
        let before = own[keyPath: field]
        let beforeMatch = own.sceneColorMatch
        let clearsMatch = clearsSceneColorMatch && beforeMatch != nil
        guard before != value || clearsMatch else { return false }
        let opening = frameLookBeingRestored(url)
        var editedFields = FrameLookFields.forField(field)
        if clearsSceneColorMatch { editedFields.insert(.sceneColorMatch) }
        let openingFields = opening?.record(editedFields) ?? []
        own[keyPath: field] = value
        if clearsSceneColorMatch { own.sceneColorMatch = nil }
        setRestoredFrameControls(own, url: url)
        registerLookUndo(actionName, before: (value: before, match: beforeMatch, undo: true),
                         after: (value: value, match: clearsSceneColorMatch ? nil : beforeMatch, undo: false)) { model, entry in
            guard model.manualGeneration == generation, model.frameMove == nil, !model.isScanning,
                  let frame = model.roll?.frames.first(where: { $0.url == url }) else { return false }
            if model.halationAdjusting == .frame(url), field == \FrameControls.halation || field == \FrameControls.self {
                model.suspendHalationAdjusting(writing: false)
            }
            var own = model.frameControls(frame)
            own[keyPath: field] = entry.value
            if clearsSceneColorMatch { own.sceneColorMatch = entry.match }
            if entry.undo {
                if let verified = opening?.verified { own.take(openingFields, from: verified) }
                opening?.edited.subtract(openingFields)
            } else {
                opening?.edited.formUnion(openingFields)
            }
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

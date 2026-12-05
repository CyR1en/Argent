import ArgentAgent
import ArgentCore
import ArgentRoll
import CryptoKit
import Foundation

struct AgentFrameReference: Equatable, Sendable {
    let openingID: UUID
    let frameID: UUID
    var revision: String?

    init(openingID: UUID, frameID: UUID, revision: String? = nil) {
        self.openingID = openingID
        self.frameID = frameID
        self.revision = revision
    }

    init(_ value: AgentValue) throws(AgentCode) {
        guard case .object(let fields) = value,
              case .string(let opening)? = fields["opening_id"], let openingID = UUID(uuidString: opening),
              case .string(let frame)? = fields["frame_id"], let frameID = UUID(uuidString: frame)
        else { throw .invalidArguments }
        let revision: String?
        if let value = fields["revision"] {
            guard case .string(let digest) = value, Self.isRevision(digest) else { throw .invalidArguments }
            revision = digest
        } else {
            revision = nil
        }
        self.init(openingID: openingID, frameID: frameID, revision: revision)
    }

    var value: AgentValue {
        var fields: AgentObject = [
            "opening_id": .string(openingID.uuidString),
            "frame_id": .string(frameID.uuidString),
        ]
        if let revision { fields["revision"] = .string(revision) }
        return .object(fields)
    }

    static func isRevision(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

@MainActor
final class AgentReferences {
    private struct CachedRevision<Inputs> {
        let inputs: Inputs
        let digest: String?
    }

    private struct FrameInputs: Encodable, Equatable {
        let sha256: String
        let source: SourceStamp
        let edit: ManualEdit?
        let own: FrameControls
        let look: AgentLook
        let changeCount: UInt64
        let rollLookChangeCount: UInt64
    }

    private struct FrameVersion: Encodable {
        let inputs: FrameInputs
        let nonce = UUID()
    }

    private struct RollInputs: Encodable, Equatable {
        let look: AgentLook
        let changeCount: UInt64
        let stockVersion: Int
    }

    private struct Opening {
        let id = UUID()
        let generation: UUID
        /// `RollModel.frameArrivals` when it was made: frames leaving and arriving without a scan make another.
        let arrivals: Int
        let folder: URL
        let count: Int
        let ids: [URL: UUID]
        let slots: [UUID: Int]
        var stockVersion: Int?
        var stockRevisions: [Int: String] = [:]
        var frameRevisions: [URL: CachedRevision<FrameInputs>] = [:]
        var rollRevision: CachedRevision<RollInputs>?

        init(roll: Roll, generation: UUID, arrivals: Int) {
            self.generation = generation
            self.arrivals = arrivals
            folder = roll.folder
            count = roll.frames.count
            var ids: [URL: UUID] = [:]
            var slots: [UUID: Int] = [:]
            for (slot, frame) in roll.frames.enumerated() {
                let id = UUID()
                ids[frame.url] = id
                slots[id] = slot
            }
            self.ids = ids
            self.slots = slots
        }
    }

    private var opening: Opening?
    private weak var editState: AgentEditState?

    func clear() {
        editState?.clearParts()
        editState = nil
        opening = nil
    }

    @discardableResult
    func synchronize(with model: RollModel) -> UUID? {
        guard let roll = model.roll else {
            clear()
            return nil
        }
        editState = model.agentEdits
        // A move only removes frames. A scan installs a new manual generation, even for the same folder. A merge, an Edit
        // Merge and a Separate bring frames in without a scan, and two of them can leave the count as it was.
        if opening?.generation != model.manualGeneration || opening?.folder != roll.folder || opening?.count != roll.frames.count
            || opening?.arrivals != model.frameArrivals {
            opening = Opening(roll: roll, generation: model.manualGeneration, arrivals: model.frameArrivals)
        }
        return opening?.id
    }

    func reference(for frame: Frame, in model: RollModel) -> AgentFrameReference? {
        guard let openingID = synchronize(with: model), let id = opening?.ids[frame.url] else { return nil }
        return AgentFrameReference(openingID: openingID, frameID: id, revision: revision(of: frame, in: model))
    }

    func resolve(_ reference: AgentFrameReference, in model: RollModel, forWrite: Bool = false) throws(AgentCode) -> Frame {
        guard synchronize(with: model) == reference.openingID else { throw .rollChanged }
        guard let roll = model.roll, let slot = opening?.slots[reference.frameID], let frame = roll.frames[safe: slot],
              opening?.ids[frame.url] == reference.frameID
        else { throw .unknownReference }
        guard Self.isInsideRoll(frame, roll: roll) else { throw .sourceUnavailable }
        if forWrite {
            guard let expected = reference.revision else { throw .invalidArguments }
            guard let current = revision(of: frame, in: model) else {
                let readable = SourceStamp.of(frame.url) != nil && FileManager.default.isReadableFile(atPath: frame.url.path)
                throw readable ? .notReady : .sourceUnavailable
            }
            guard expected == current else { throw .editChanged }
        }
        return frame
    }

    func revision(of frame: Frame, in model: RollModel) -> String? {
        guard synchronize(with: model) != nil, let roll = model.roll else { return nil }
        guard Self.isInsideRoll(frame, roll: roll) else {
            opening?.frameRevisions.removeValue(forKey: frame.url)
            return nil
        }
        let verified: SourceDigests.Verified?
        let source = SourceStamp.of(frame.url)
        if let ready = model.manualReadySources[frame.url], ready.source == source {
            verified = ready
        } else {
            verified = SourceDigests.shared.known(frame.url)
        }
        guard let verified else {
            opening?.frameRevisions.removeValue(forKey: frame.url)
            return nil
        }
        let own = model.frameControls(frame)
        let index = model.stockIndex(for: frame)
        let stock = model.installedStocks[safe: index]
        let look = AgentLook(stockID: own.stock ?? model.missingRollStockID ?? model.currentStock?.id,
                             renderedStockID: stock?.id,
                             stockRevision: stockRevision(stock, at: index, in: model),
                             controls: model.controls(for: frame), grain: model.grain(for: frame),
                             halation: model.halation(for: frame))
        let inputs = FrameInputs(sha256: verified.sha256, source: verified.source,
                                 edit: Self.committedEdit(for: frame, in: model), own: own, look: look,
                                 changeCount: model.agentEdits.changeCount(for: frame.url),
                                 rollLookChangeCount: model.rollLookChangeCount)
        if let cached = opening?.frameRevisions[frame.url], cached.inputs == inputs { return cached.digest }
        let digest = Self.digest(FrameVersion(inputs: inputs))
        opening?.frameRevisions[frame.url] = CachedRevision(inputs: inputs, digest: digest)
        return digest
    }

    func rollLook(in model: RollModel) -> (look: AgentLook, revision: String?) {
        let stock = model.currentStock
        let look = AgentLook(stockID: model.missingRollStockID ?? stock?.id, renderedStockID: stock?.id,
                             stockRevision: stockRevision(stock, at: model.stockIndex, in: model),
                             controls: model.controls, grain: model.output.grain, halation: model.output.halation)
        let inputs = RollInputs(look: look, changeCount: model.rollLookChangeCount, stockVersion: model.stockVersion)
        if let cached = opening?.rollRevision, cached.inputs == inputs { return (look, cached.digest) }
        let digest = Self.digest(inputs)
        opening?.rollRevision = CachedRevision(inputs: inputs, digest: digest)
        return (look, digest)
    }

    private func stockRevision(_ stock: Stock?, at index: Int, in model: RollModel) -> String? {
        guard let stock else { return nil }
        if opening?.stockVersion != model.stockVersion {
            opening?.stockVersion = model.stockVersion
            opening?.stockRevisions.removeAll(keepingCapacity: true)
        }
        if let cached = opening?.stockRevisions[index] { return cached }
        let digest = Self.stockRevision(stock, renderDigest: model.stockDigests[safe: index])
        opening?.stockRevisions[index] = digest
        return digest
    }

    static func committedEdit(for frame: Frame, in model: RollModel) -> ManualEdit? {
        if let gesture = model.manualGestures[frame.url] { return gesture.edit }
        return model.manualEdits[frame.url]
    }

    private static func isInsideRoll(_ frame: Frame, roll: Roll) -> Bool {
        let folder = roll.folder.canonicalPath
        let path = frame.url.canonicalPath
        return path == frame.url.standardizedFileURL.path && path.hasPrefix(folder == "/" ? folder : folder + "/")
    }

    static func stockRevision(_ stock: Stock, renderDigest: String? = nil) -> String? {
        struct Contents: Encodable {
            let renderDigest: String
            let negativeStopsBelowMidGray: Float
            let negativeStopsAboveMidGray: Float
            let negativeMidGray: Float
            let id: String
            let name: String
            let origin: Stock.Origin
            let status: String
            let modelledFilm: String?
            let modelledPrint: String?
            let canisterColor: Stock.CanisterColor?
            let characterLine: String?
            let hasSpec: Bool
        }
        let encoding = stock.negative.encoding
        return digest(Contents(renderDigest: renderDigest ?? stock.digest,
                               negativeStopsBelowMidGray: encoding.stopsBelowMidGray,
                               negativeStopsAboveMidGray: encoding.stopsAboveMidGray, negativeMidGray: encoding.midGray,
                               id: stock.id, name: stock.displayName,
                               origin: stock.origin, status: stock.status, modelledFilm: stock.modelledFilm,
                               modelledPrint: stock.modelledPrint, canisterColor: stock.canisterColor,
                               characterLine: stock.characterLine, hasSpec: stock.hasSpec))
    }

    static func presetRevision(_ preset: UserPreset) -> String? { digest(preset) }

    nonisolated static func digest(_ value: some Encodable) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

struct AgentLook: Encodable, Equatable {
    let stockID: String?
    let renderedStockID: String?
    let stockRevision: String?
    let controls: RollControls
    let grain: OutputSettings.Grain
    let halation: Int
}

extension RollControls.LabBalance {
    var agentValue: AgentLabBalance {
        switch self {
        case .auto: .auto
        case .autoSceneColor: .autoSceneColor
        case .autoCommonPrint: .autoCommonPrint
        case .autoMaterialPrint: .autoMaterialPrint
        case .neutral: .neutral
        case .warm: .warm
        case .cool: .cool
        }
    }

    init(_ balance: AgentLabBalance) {
        switch balance {
        case .auto: self = .auto
        case .autoSceneColor: self = .autoSceneColor
        case .autoCommonPrint: self = .autoCommonPrint
        case .autoMaterialPrint: self = .autoMaterialPrint
        case .neutral: self = .neutral
        case .warm: self = .warm
        case .cool: self = .cool
        }
    }
}

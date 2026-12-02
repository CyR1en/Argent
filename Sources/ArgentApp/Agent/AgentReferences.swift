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
    private struct Opening {
        let id = UUID()
        let generation: UUID
        let folder: URL
        let count: Int
        let ids: [URL: UUID]
        let slots: [UUID: Int]

        init(roll: Roll, generation: UUID) {
            self.generation = generation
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

    func clear() { opening = nil }

    @discardableResult
    func synchronize(with model: RollModel) -> UUID? {
        guard let roll = model.roll else {
            opening = nil
            return nil
        }
        // A move only removes frames. A scan installs a new manual generation, even for the same folder.
        if opening?.generation != model.manualGeneration || opening?.folder != roll.folder || opening?.count != roll.frames.count {
            opening = Opening(roll: roll, generation: model.manualGeneration)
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
            guard let current = revision(of: frame, in: model) else { throw .sourceUnavailable }
            guard expected == current else { throw .editChanged }
        }
        return frame
    }

    func revision(of frame: Frame, in model: RollModel) -> String? {
        guard let roll = model.roll, Self.isInsideRoll(frame, roll: roll) else { return nil }
        let verified: SourceDigests.Verified?
        let source = SourceStamp.of(frame.url)
        if let ready = model.manualReadySources[frame.url], ready.source == source {
            verified = ready
        } else {
            verified = SourceDigests.shared.known(frame.url)
        }
        guard let verified else { return nil }
        let own = model.frameControls(frame)
        let look = AgentLook(stockID: own.stock ?? model.missingRollStockID ?? model.currentStock?.id,
                             renderedStockID: model.stock(for: frame)?.id,
                             renderDigest: model.stockDigests[safe: model.stockIndex(for: frame)],
                             controls: model.controls(for: frame), grain: model.grain(for: frame),
                             halation: model.halation(for: frame))
        return Self.frameRevision(raw: verified, edit: Self.committedEdit(for: frame, in: model), own: own, look: look)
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

    static func frameRevision(raw: SourceDigests.Verified, edit: ManualEdit?, own: FrameControls,
                              look: AgentLook) -> String? {
        struct Inputs: Encodable {
            let sha256: String
            let source: SourceStamp
            let edit: ManualEdit?
            let own: FrameControls
            let look: AgentLook
        }
        return digest(Inputs(sha256: raw.sha256, source: raw.source, edit: edit, own: own, look: look))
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

struct AgentLook: Encodable {
    var stockID: String?
    var renderedStockID: String?
    var renderDigest: String?
    var controls: RollControls
    var grain: OutputSettings.Grain
    var halation: Int

    @MainActor init(roll model: RollModel) {
        self.init(stockID: model.missingRollStockID ?? model.currentStock?.id,
                  renderedStockID: model.currentStock?.id, renderDigest: model.stockDigests[safe: model.stockIndex],
                  controls: model.controls, grain: model.output.grain, halation: model.output.halation)
    }

    init(stockID: String?, renderedStockID: String?, renderDigest: String?, controls: RollControls,
         grain: OutputSettings.Grain, halation: Int) {
        self.stockID = stockID
        self.renderedStockID = renderedStockID
        self.renderDigest = renderDigest
        self.controls = controls
        self.grain = grain
        self.halation = halation
    }

    var revision: String? { AgentReferences.digest(self) }
}

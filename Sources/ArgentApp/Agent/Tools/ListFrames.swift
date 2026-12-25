import ArgentAgent
import ArgentCore
import ArgentRoll
import Foundation

extension AgentToolHandler {
    static let listFrames = AgentToolHandler("list_frames") { call, context in
        try context.checkAccess(.details)
        let model = context.model
        let references = context.state.references
        guard let roll = model.roll, references.synchronize(with: model) == context.openingID else {
            throw AgentCode.rollChanged
        }
        guard call.arguments.keys.allSatisfy({ ["page_size", "cursor", "only"].contains($0) }) else {
            throw AgentCode.invalidArguments
        }
        let limit: Int
        switch call.arguments["page_size"] {
        case nil: limit = AgentCatalogue.listFramesDefaultPageSize
        case .integer(let value): limit = Int(clamping: value)
        case .number(let value): limit = Int(exactly: value) ?? 0
        default: return AgentToolResult(fields: ["field": .string("page_size")], code: .invalidArguments)
        }
        guard (1...AgentCatalogue.listFramesMaximumPageSize).contains(limit) else {
            return AgentToolResult(fields: ["field": .string("page_size")], code: .outOfRange)
        }
        let start: Int
        if let value = call.arguments["cursor"] {
            do throws(AgentCode) {
                start = try AgentRollCursor.start(value, opening: context.openingID, count: roll.frames.count)
            } catch {
                return AgentToolResult(fields: ["field": .string("cursor")], code: error)
            }
        } else {
            start = 0
        }
        let only: AgentFrameFilter?
        do throws(AgentCode) {
            only = try AgentFilteredFrames.filter(call.arguments["only"])
        } catch {
            return AgentToolResult(fields: ["field": .string("only")], code: error)
        }
        let page = AgentFilteredFrames(only, in: model)
            .page(from: start, limit: limit, bytesPerFrame: AgentCatalogue.listFramesBytesPerFrame, opening: context.openingID)
        let raws = page.places.map { roll.frames[$0] }
        let folder = roll.folder
        let deadline = context.deadline
        let headers = try await withThrowingTaskGroup(of: [FrameReadHeader].self) { group in
            group.addTask { try frameReadHeaders(raws, inside: folder, deadline: deadline) }
            guard let headers = try await group.next() else { throw AgentCode.internalError }
            return headers
        }
        try Task.checkCancellation()
        try context.checkAccess(.details)
        guard references.synchronize(with: model) == context.openingID else { throw AgentCode.rollChanged }
        guard ContinuousClock.now < deadline else { throw AgentCode.timedOut }
        try await AgentFrameLook.fillRevisions(of: raws, until: min(deadline, .now + .seconds(5)), in: context)

        let frames = try zip(page.places, headers).map { index, header -> AgentValue in
            let frame = roll.frames[index]
            guard let reference = references.reference(for: frame, in: model) else { throw AgentCode.internalError }
            let previous = index > 0 ? roll.frames[index - 1].info.captureDate : nil
            return .object(frameListItem(frame, reference: reference, previous: previous, header: header, model: model))
        }
        return AgentToolResult(fields: [
            "frames": .array(frames),
            "next_cursor": page.next,
        ])
    }
}

enum AgentRollCursor {
    static func value(opening: UUID, start: Int) -> AgentValue {
        .string("\(opening.uuidString):\(start)")
    }

    static func start(_ value: AgentValue, opening: UUID, count: Int) throws(AgentCode) -> Int {
        guard case .string(let cursor) = value, cursor.utf8.count <= 56 else { throw .invalidArguments }
        let parts = cursor.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].utf8.count == 36, let cursorOpening = UUID(uuidString: String(parts[0])),
              parts[1].first != "0", parts[1].utf8.allSatisfy({ (48...57).contains($0) }),
              let start = Int(parts[1])
        else { throw .invalidArguments }
        guard cursorOpening == opening else { throw .rollChanged }
        guard start > 0, start < count else { throw .invalidArguments }
        return start
    }
}

private struct FrameReadHeader: Sendable {
    let available: Bool
    let size: ARWLayout.Size?
}

private func frameReadHeaders(_ frames: [Frame], inside folder: URL,
                              deadline: ContinuousClock.Instant) throws -> [FrameReadHeader] {
    let root = folder.canonicalPath
    let prefix = root == "/" ? root : root + "/"
    return try frames.map { frame in
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw AgentCode.timedOut }
        let path = frame.url.canonicalPath
        guard path.hasPrefix(prefix), path == frame.url.standardizedFileURL.path,
              let source = SourceStamp.of(frame.url) else { return FrameReadHeader(available: false, size: nil) }
        let size = (try? ARWLayout.read(from: frame.baseURL))?.cropSize
        guard SourceStamp.of(frame.url) == source, frame.url.canonicalPath == path else {
            return FrameReadHeader(available: false, size: nil)
        }
        return FrameReadHeader(available: true, size: size)
    }
}

@MainActor
private func frameListItem(_ frame: Frame, reference: AgentFrameReference, previous: Date?, header: FrameReadHeader,
                           model: RollModel) -> AgentObject {
    let info = frame.info
    let gap = previous.flatMap { earlier in info.captureDate.map { $0.timeIntervalSince(earlier) } }
    let own = model.frameControls(frame)
    let edit = AgentReferences.committedEdit(for: frame, in: model)
    let hasIssue = !header.available || model.measurementFailures[frame.url] != nil || model.manualSaveFailures[frame.url] != nil
        || model.maskSeedUnsaved.contains(frame.url) || model.unavailableStockReason(for: frame) != nil
        || model.manualIssue(for: frame) != nil || edit.map(hasUnfinishedMaskForDevelop) == true
    return [
        "reference": reference.value,
        "name": AgentResultBuilder.label(frame.name),
        "gap_seconds": frameReadNumber(gap, includingZero: true),
        "iso": info.iso.flatMap { $0 > 0 ? .integer(Int64($0)) : nil } ?? .null,
        "shutter_seconds": frameReadNumber(info.exposureTime),
        "aperture": frameReadNumber(info.fNumber),
        "focal_length_mm": frameReadNumber(info.lensMetadata.focalLength),
        "pixel_size": header.size.map {
            .object(["width": .integer(Int64($0.width)), "height": .integer(Int64($0.height))])
        } ?? .null,
        "flagged": .bool(model.isFlagged(frame)),
        "edited": .bool(AgentReferences.isEdited(frame, in: model)),
        "edited_parts": AgentResultBuilder.editedParts(of: frame, in: model),
        "has_own_stock": .bool(own.stock != nil),
        "has_develop_receipt": .bool(model.manualRecipes[frame.url]?.develops.isEmpty == false),
        "has_issue": .bool(hasIssue),
    ]
}

private func hasUnfinishedMaskForDevelop(_ edit: ManualEdit) -> Bool {
    guard edit.adjustments.masks.masks.contains(where: { !$0.pendingSmart.isEmpty }),
          let manual = try? ManualRenderSettings(adjustments: edit.adjustments, referenceStops: edit.baseline.aim.level,
                                                version: edit.curveVersion) else { return false }
    return !MaskSeeds.needs(manual).pending.isEmpty
}

private func frameReadNumber(_ value: Double?, includingZero: Bool = false) -> AgentValue {
    guard let value, value.isFinite, value > 0 || (includingZero && value == 0) else { return .null }
    return .number(value)
}

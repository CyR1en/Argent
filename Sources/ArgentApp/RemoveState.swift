import ArgentCore
import ArgentRoll
import Foundation
import Observation

struct RemoveCoverage: Equatable, Sendable {
    var width: Int
    var height: Int
    var values: [UInt8]
    var frame = CGRect(x: 0, y: 0, width: 1, height: 1)

    /// Compared several times on the main thread at each stroke's end, by the model and by every view that shows the selection.
    static func == (a: RemoveCoverage, b: RemoveCoverage) -> Bool {
        guard a.width == b.width, a.height == b.height, a.frame == b.frame, a.values.count == b.values.count else { return false }
        return a.values.withUnsafeBytes { mine in
            b.values.withUnsafeBytes { other in
                guard let at = mine.baseAddress, let to = other.baseAddress, at != to else { return true }
                return memcmp(at, to, mine.count) == 0
            }
        }
    }
}

struct RemoveSelectionState: Equatable, Sendable {
    var coverage: RemoveCoverage?
    var stroke: [CGPoint] = []
    var strokeSubtracts = false
    var isSnapping = false
    var snapsToObject = true
    var snap: ObjectSelector.Availability = .unavailable("Snap to Object is not built yet")

    var canRemove: Bool { coverage != nil && !isSnapping }
}

struct RemovalRowState: Identifiable, Equatable, Sendable {
    let id: UUID
    var number: Int
    var isOn = true
    var includesEffects = true
    var isPending = false
    var caption: Caption?

    var title: String { "Removal \(number)" }

    enum Caption: Equatable, Sendable {
        case preparing(Double?)
        case loading
        case waitingForDevelop
        case queued
        case removing(step: Int, of: Int)
        case failed(String)
        case missing
        case redrewFace
        case olderDecode
        case soft
        case healed

        var text: String {
            switch self {
            case .preparing(let fraction?): "Preparing Remove… \(Int((fraction * 100).rounded())) %"
            case .preparing(nil): "Preparing Remove…"
            case .loading: "Loading the model…"
            case .waitingForDevelop: "Waiting for the develop…"
            case .queued: "Waiting for another removal…"
            case .removing(let step, let of): "Removing… \(step) of \(of)"
            case .failed: "Could not remove it"
            case .missing: "Patch missing"
            case .redrewFace: "Redrew part of a face"
            case .olderDecode: "Made before the decoder changed"
            case .soft: "Soft at full size"
            case .healed: "Filled from its surroundings"
            }
        }

        var help: String? {
            switch self {
            case .failed(let why): why
            case .missing: "This removal’s pixels are not in the library or beside the RAW. Delete it, or put its .argentpatches pack back."
            case .redrewFace: "This removal drew new pixels inside a face. Look at it at full size before you develop."
            case .olderDecode: "The frame is decoded differently now than when this was made. Try Again makes it again."
            case .soft: "The model works at a small size, so a large removal is soft at 100 %."
            case .healed: "What is round this is smooth, so it was filled from that and no model ran. Try Again asks the model."
            default: nil
            }
        }

        var isBusy: Bool {
            switch self {
            case .preparing, .loading, .waitingForDevelop, .queued, .removing: true
            default: false
            }
        }

        var progress: Double? {
            switch self {
            case .preparing(let fraction): fraction
            case .removing(let step, let of): of > 0 ? Double(step) / Double(of) : nil
            default: nil
            }
        }

        var symbol: String? { self == .redrewFace ? "face.dashed" : nil }

        var opensFace: Bool { self == .redrewFace }
    }

    static func caption(run: Caption?, isMissing: Bool, redrewFace: Bool, olderDecode: Bool, isSoft: Bool, isHealed: Bool = false) -> Caption? {
        if let run { return run }
        if isMissing { return .missing }
        if redrewFace { return .redrewFace }
        if olderDecode { return .olderDecode }
        if isSoft { return .soft }
        return isHealed ? .healed : nil
    }

    static func caption(for progress: RemovalQueue.Progress) -> Caption {
        switch progress {
        case .waiting(_, forDevelop: true): .waitingForDevelop
        case .waiting(.preparing(let fraction), forDevelop: false): .preparing(fraction)
        case .waiting(_, forDevelop: false): .loading
        case .queued: .queued
        case .step(let step, of: let of): .removing(step: step, of: of)
        }
    }

    var canCancel: Bool { caption?.isBusy == true }
    var canToggle: Bool { !isPending && caption != .missing }
    var canRemake: Bool { !isPending && caption?.isBusy != true }
    var canDelete: Bool { !isPending }
}

@MainActor @Observable
final class RemoveSession {
    var frame: URL?
    var selection = RemoveSelectionState()
    var pending: [URL: [RemovalRowState]] = [:]
    var remaking: [UUID: RemovalRowState.Caption] = [:]
    var engine: RemovalEngineState = .absent("Remove is not built yet")
    var needsModel = false
    var brushSize: Double = 4
    var hovered: UUID?

    func reset() {
        if frame != nil { frame = nil }
        let cleared = RemoveSelectionState(snapsToObject: selection.snapsToObject, snap: selection.snap)
        if selection != cleared { selection = cleared }
        if hovered != nil { hovered = nil }
    }
}

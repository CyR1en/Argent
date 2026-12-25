import ArgentAgent
import ArgentRoll
import Foundation

/// The frames of the open roll that a tool's `only` keeps, in the roll's order, each by its place in the whole roll.
@MainActor
struct AgentFilteredFrames {
    let places: [Int]
    private let frames: [Frame]

    init(_ only: AgentFrameFilter?, in model: RollModel) {
        let frames = model.roll?.frames ?? []
        let keeps: (Frame) -> Bool
        switch only {
        case nil: keeps = { _ in true }
        case .flagged: keeps = { model.isFlagged($0) }
        case .unflagged: keeps = { !model.isFlagged($0) }
        case .shown:
            let shown = Set(model.shownFrames.map(\.url))
            keeps = { shown.contains($0.url) }
        case .edited: keeps = { AgentReferences.isEdited($0, in: model) }
        case .unedited: keeps = { !AgentReferences.isEdited($0, in: model) }
        }
        self.frames = frames
        places = frames.indices.filter { keeps(frames[$0]) }
    }

    /// The next cursor is the place after the page's last frame, not the next frame kept: one that the filter
    /// takes in between the two before the next call is still ahead of it.
    func page(from start: Int, limit: Int, bytesPerFrame: Int, opening: UUID) -> (places: [Int], next: AgentValue) {
        let ahead = places.drop { $0 < start }
        let page = Array(ahead.prefix(room(from: start, limit: limit, bytesPerFrame: bytesPerFrame)))
        guard let last = page.last, page.count < ahead.count else { return (page, .null) }
        return (page, AgentRollCursor.value(opening: opening, start: last + 1))
    }

    /// How many frames from `start` on, `limit` at most, fit in a reply that a host passes on whole, where each takes `bytesPerFrame` beside its
    /// name. The cursor and the reply's other fields have the last 500 bytes.
    func room(from start: Int, limit: Int, bytesPerFrame: Int) -> Int {
        var left = AgentCatalogue.resultTextMaximum - 500
        return places.drop { $0 < start }.prefix(limit).prefix { place in
            let name = AgentResultBuilder.singleLine(frames[place].name, maximum: AgentCatalogue.resultLabelMaximum)
            // JSON writes a quote and a backslash as two bytes.
            left -= bytesPerFrame + name.utf8.count + name.utf8.count { $0 == UInt8(ascii: "\"") || $0 == UInt8(ascii: "\\") }
            return left >= 0
        }.count
    }

    static func filter(_ value: AgentValue?) throws(AgentCode) -> AgentFrameFilter? {
        guard let value else { return nil }
        guard case .string(let name) = value, let only = AgentFrameFilter(rawValue: name) else { throw .invalidArguments }
        return only
    }
}

import AppKit

enum SelectionClick: Equatable, Sendable {
    case alone
    case toggle
    case range

    init(_ flags: NSEvent.ModifierFlags) {
        self = flags.contains(.command) ? .toggle : flags.contains(.shift) ? .range : .alone
    }
}

struct MultiSelection<ID: Hashable & Sendable>: Equatable, Sendable {
    private(set) var lead: ID?
    private(set) var items: Set<ID> = []
    private(set) var pivot: ID?

    var isSeveral: Bool { items.count > 1 }

    mutating func selectAlone(_ id: ID?) {
        lead = id
        items = id.map { [$0] } ?? []
        pivot = id
    }

    mutating func toggle(_ id: ID, in shown: [ID]) {
        guard items.contains(id) else {
            items.insert(id)
            lead = id
            pivot = id
            return
        }
        guard items.count > 1 else { return }
        items.remove(id)
        if lead == id { lead = nearest(to: id, in: shown) ?? items.first }
        pivot = lead
    }

    mutating func selectRange(to id: ID, in shown: [ID]) {
        let start = pivot ?? lead ?? id
        if let from = shown.firstIndex(of: start), let to = shown.firstIndex(of: id) {
            items = Set(shown[min(from, to)...max(from, to)])
        } else {
            items = [id]
        }
        lead = id
        pivot = start
    }

    mutating func selectAll(in shown: [ID]) {
        guard let first = shown.first else { return }
        let lead = lead.flatMap { shown.contains($0) ? $0 : nil } ?? first
        self.lead = lead
        items = Set(shown)
        pivot = lead
    }

    mutating func collapse() {
        selectAlone(lead)
    }

    mutating func lead(with id: ID) {
        guard items.contains(id) else { return }
        lead = id
    }

    mutating func keep(in shown: [ID]) {
        guard items.count > 1 else { return }
        items.formIntersection(shown)
        if let lead { items.insert(lead) }
        if let pivot, !items.contains(pivot) { self.pivot = lead }
    }

    func ordered(in shown: [ID]) -> [ID] {
        shown.filter(items.contains)
    }

    func acted(on id: ID, in shown: [ID]) -> [ID] {
        items.count > 1 && items.contains(id) ? ordered(in: shown) : [id]
    }

    private func nearest(to id: ID, in shown: [ID]) -> ID? {
        guard let place = shown.firstIndex(of: id) else { return shown.first(where: items.contains) }
        let places = shown.indices.filter { items.contains(shown[$0]) }
        return places.min { abs($0 - place) == abs($1 - place) ? $0 > $1 : abs($0 - place) < abs($1 - place) }.map { shown[$0] }
    }
}

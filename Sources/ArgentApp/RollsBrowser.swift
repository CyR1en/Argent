import ArgentRoll
import SwiftUI

enum RollsLayout: String, CaseIterable {
    case filmstrips, covers

    var title: String {
        switch self {
        case .filmstrips: "Filmstrips"
        case .covers: "Covers"
        }
    }
}

enum RollPresentation: Hashable, Identifiable {
    case preview(UUID, index: Int)
    case offline(UUID)
    case info(UUID)
    case remove(UUID)
    case shortcuts

    var id: Self { self }

    var rollID: UUID? {
        switch self {
        case .preview(let id, _), .offline(let id), .info(let id), .remove(let id): id
        case .shortcuts: nil
        }
    }
}

@MainActor @Observable final class RollsBrowser {
    enum LayoutPosition: Equatable {
        case roll(UUID, returnTo: CGFloat)
        case offset(CGFloat)
    }

    var query = "" {
        didSet {
            collapsedMatches.removeAll()
            scrollToTop()
        }
    }
    var oldestFirst = false {
        didSet { scrollToTop() }
    }
    var presentation: RollPresentation?
    var position = ScrollPosition(y: 0)
    private var collapsed: Set<RollMonth.ID> = []
    private var collapsedMatches: Set<RollMonth.ID> = []
    @ObservationIgnored var offset: CGFloat = 0
    @ObservationIgnored var visible: Set<UUID> = []
    @ObservationIgnored var layoutPosition: LayoutPosition?

    var isSearching: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    func scrollToTop() {
        layoutPosition = nil
        offset = 0
        position.scrollTo(y: 0)
    }

    func switchLayout(to layout: RollsLayout, settings: AppearanceSettings, model: RollModel) {
        guard layout != settings.rollsLayout else { return }
        if case .roll(_, let previous) = layoutPosition {
            layoutPosition = .offset(previous)
        } else if offset > 0, let first = results(in: model).months.lazy.flatMap(\.rolls).first(where: { visible.contains($0.id) }) {
            layoutPosition = .roll(first.id, returnTo: offset)
        } else {
            scrollToTop()
        }
        settings.rollsLayout = layout
    }

    func isCollapsed(_ month: RollMonth) -> Bool {
        (isSearching ? collapsedMatches : collapsed).contains(month.id)
    }

    func toggle(_ month: RollMonth) {
        if isSearching {
            collapsedMatches.formSymmetricDifference([month.id])
        } else {
            collapsed.formSymmetricDifference([month.id])
        }
        layoutPosition = nil
    }

    func results(in model: RollModel) -> RollsResults {
        let rolls = model.libraryRolls(matching: query, oldestFirst: oldestFirst)
        return RollsResults(months: RollMonth.grouping(rolls, oldestFirst: oldestFirst), count: rolls.count,
                            frames: rolls.reduce(0) { $0 + ($1.framesShown ?? 0) })
    }
}

struct RollsResults {
    var months: [RollMonth]
    var count: Int
    var frames: Int

    static func rollCount(_ value: Int) -> String {
        value == 1 ? "1 roll" : "\(value.formatted()) rolls"
    }

    var summary: String {
        let rolls = Self.rollCount(count)
        if count > 0, frames == 0 { return rolls }
        return rolls + (frames == 1 ? "  ·  1 frame" : "  ·  \(frames.formatted()) frames")
    }
}

extension BookmarkStore.LibraryRoll {
    var displayName: String {
        name == RollDates.iso(self) ? date.formatted(RollDates.style(self).month(.wide).day()) : name
    }

    var dateStamp: String {
        let style = RollDates.style(self)
        return date.formatted(name == RollDates.iso(self) ? style.weekday(.wide) : style.weekday(.abbreviated).month(.abbreviated).day())
    }

    var sourceLabel: String {
        switch origin {
        case .imported: source ?? "Imported"
        case .inPlace: volume ?? "In place"
        }
    }

    var sourceDescription: String {
        switch origin {
        case .imported: source.map { "Imported from \($0)" } ?? "Imported"
        case .inPlace: volume.map { "Added in place on \($0)" } ?? "Added in place"
        }
    }
}

struct RollSearchIndex: Sendable {
    private struct Fields: Equatable {
        let name: String
        let source: String
        let date: Date
        let zone: TimeZone
        let locale: Locale

        func terms() -> [String] {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: zone)
            return [
                name, source, RollDates.iso(date, calendar: calendar),
                date.formatted(style.weekday(.wide).month(.wide).day().year()),
                date.formatted(style.weekday(.abbreviated).month(.abbreviated).day().year()),
                date.formatted(style.month(.wide).year()),
                date.formatted(style.month(.wide).day()),
                date.formatted(style.weekday(.wide)),
                date.formatted(style.weekday(.abbreviated).month(.abbreviated).day()),
            ].map { normalize($0, locale: locale) }
        }
    }

    private var entries: [UUID: (fields: Fields, terms: [String])] = [:]
    var isEmpty: Bool { entries.isEmpty }

    @concurrent static func prepared(for rolls: [BookmarkStore.LibraryRoll]) async -> Self {
        var index = Self()
        let locale = Locale.current, zone = TimeZone.current
        for roll in rolls {
            guard !Task.isCancelled else { break }
            _ = index.terms(for: roll, locale: locale, localTimeZone: zone)
        }
        return index
    }

    private mutating func terms(for roll: BookmarkStore.LibraryRoll, locale: Locale, localTimeZone: TimeZone) -> [String] {
        let fields = Fields(name: roll.name, source: roll.sourceLabel, date: roll.date,
                            zone: RollDates.timeZone(for: roll, localTimeZone: localTimeZone), locale: locale)
        if let cached = entries[roll.id], cached.fields == fields { return cached.terms }
        let terms = fields.terms()
        entries[roll.id] = (fields, terms)
        return terms
    }

    private static func normalize(_ text: String, locale: Locale) -> String {
        text.replacingOccurrences(of: ",", with: "").folding(options: [.caseInsensitive, .diacriticInsensitive], locale: locale)
    }

    mutating func filter(_ rolls: [BookmarkStore.LibraryRoll], matching query: String,
                         locale: Locale = .current, localTimeZone: TimeZone = .current) -> [BookmarkStore.LibraryRoll] {
        guard !query.isEmpty else { return rolls }
        let needle = Self.normalize(query, locale: locale).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return rolls }
        let matches = rolls.filter { roll in
            terms(for: roll, locale: locale, localTimeZone: localTimeZone).contains { $0.contains(needle) }
        }
        if entries.count > rolls.count {
            let ids = Set(rolls.map(\.id))
            entries = entries.filter { ids.contains($0.key) }
        }
        return matches
    }
}

enum RollDates {
    static func timeZone(for roll: BookmarkStore.LibraryRoll, localTimeZone: TimeZone) -> TimeZone {
        roll.firstCapture == nil ? localTimeZone : .gmt
    }

    static func calendar(for roll: BookmarkStore.LibraryRoll, localTimeZone: TimeZone = .current) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone(for: roll, localTimeZone: localTimeZone)
        return calendar
    }

    static func style(_ roll: BookmarkStore.LibraryRoll) -> Date.FormatStyle {
        let calendar = calendar(for: roll)
        return Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone)
    }

    static func iso(_ roll: BookmarkStore.LibraryRoll) -> String {
        iso(roll.date, calendar: calendar(for: roll))
    }

    static func iso(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

struct RollMonth: Identifiable, Equatable {
    let id: String
    let title: String
    let rolls: [BookmarkStore.LibraryRoll]

    /// Capture and added dates can cross month boundaries at different instants. Collect all rolls in each displayed
    /// month, then sort the sections by year and month. The rolls in each section keep their input order.
    static func grouping(_ rolls: [BookmarkStore.LibraryRoll], oldestFirst: Bool = false,
                         localTimeZone: TimeZone = .current) -> [RollMonth] {
        let months = Dictionary(grouping: rolls) { roll in
            RollDates.calendar(for: roll, localTimeZone: localTimeZone).dateComponents([.year, .month], from: roll.date)
        }
        return months.sorted { lhs, rhs in
            let left = (lhs.key.year ?? 0, lhs.key.month ?? 0)
            let right = (rhs.key.year ?? 0, rhs.key.month ?? 0)
            return oldestFirst ? left < right : left > right
        }.map { parts, rolls in
            let id = "\(parts.year ?? 0)-\(parts.month ?? 0)"
            let first = rolls[0]
            let calendar = RollDates.calendar(for: first, localTimeZone: localTimeZone)
            let title = first.date.formatted(Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone).month(.wide).year())
            return RollMonth(id: id, title: title, rolls: rolls)
        }
    }
}

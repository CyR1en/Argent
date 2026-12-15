import AppKit
import ArgentCore
import ArgentRoll
import Foundation

/// Where Import makes a roll's folder: in ~/Pictures/Argent, or in a folder chosen in the import's panel.
enum ImportDestination: Hashable, Codable {
    case pictures
    case folder(URL)
}

/// How Import groups the frames to import into roll folders: all into one roll, or one roll per capture day.
enum ImportOrganization: String, CaseIterable, Hashable, Codable {
    case oneRoll
    case byDay

    var title: String {
        switch self {
        case .oneRoll: "One roll"
        case .byDay: "By day"
        }
    }
}

/// How the last import was made, kept for the next: whether it culled and how, how it organized rolls, and where it
/// made them. Changed on the import's own panel (`ImportPanel`), never in Settings.
struct ImportSettings: Equatable, Codable {
    var cull = CullSettings()
    var destination = ImportDestination.pictures
    var organization = ImportOrganization.oneRoll
    /// Whether Import judges which frames to leave at the source.
    var isCulling = true

    static let key = "importSettings"
}

extension ImportSettings {
    /// Stored values lie over the defaults, so a setting saved before a field existed keeps its other values.
    init(defaults: UserDefaults) {
        self = Self()
        guard let data = defaults.data(forKey: Self.key),
              let stored = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let base = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(self)) as? [String: Any]
        else { return }
        var merged = base.merging(stored) { $1 }
        if let baseCull = base["cull"] as? [String: Any], let storedCull = stored["cull"] as? [String: Any] {
            merged["cull"] = baseCull.merging(storedCull) { $1 }
        }
        if let data = try? JSONSerialization.data(withJSONObject: merged),
           let settings = try? JSONDecoder().decode(Self.self, from: data) {
            self = settings
        }
    }

    func save(to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }
}

enum SoftFocusChoice: String, CaseIterable {
    case strict, normal, loose

    var title: String { rawValue.capitalized }

    var thresholds: (softFocusBelow: Double, eyesClosedBelow: Double) {
        switch self {
        case .strict: (0.30, 0.34)
        case .normal: (0.26, 0.30)
        case .loose: (0.20, 0.24)
        }
    }

    init?(_ cull: CullSettings) {
        guard let choice = Self.allCases.first(where: { $0.thresholds == (cull.softFocusBelow, cull.eyesClosedBelow) })
        else { return nil }
        self = choice
    }

    func apply(to cull: inout CullSettings) {
        (cull.softFocusBelow, cull.eyesClosedBelow) = thresholds
    }
}

enum SameMomentChoice: String, CaseIterable {
    case narrow, normal, wide

    var title: String { rawValue.capitalized }

    var within: Double {
        switch self {
        case .narrow: 0.15
        case .normal: 0.25
        case .wide: 0.35
        }
    }

    init?(_ cull: CullSettings) {
        guard let choice = Self.allCases.first(where: { $0.within == cull.sameMomentWithin }) else { return nil }
        self = choice
    }
}

/// The a7 IV's continuous drive leaves 0.1 to 0.33 s between frames, and a second press of the shutter 0.5 s or more.
enum BurstGapChoice: String, CaseIterable {
    case short, normal, long

    var seconds: TimeInterval {
        switch self {
        case .short: 0.2
        case .normal: 0.35
        case .long: 0.6
        }
    }

    var title: String { "\(seconds.formatted(.number.precision(.fractionLength(1...2)))) s" }

    init?(_ cull: CullSettings) {
        guard let choice = Self.allCases.first(where: { $0.seconds == cull.burstGap }) else { return nil }
        self = choice
    }
}

extension RollModel {
    func setLeavesAlreadyInRoll(_ leaves: Bool) {
        reviewImport { $0.setLeavesAlreadyInRoll(leaves) }
    }

    func chooseImportDestination() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose the folder Import makes its rolls in"
        if case .folder(let folder) = importSettings.destination {
            panel.directoryURL = folder
        } else {
            // The sandbox's home is the container; the Pictures entitlement grants the real one.
            let home = getpwuid(getuid()).flatMap { String(validatingCString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
            panel.directoryURL = URL(fileURLWithPath: home).appendingPathComponent("Pictures", isDirectory: true)
        }
        panel.begin { response in
            guard response == .OK, let folder = panel.url else { return }
            MainActor.assumeIsolated { self.setImportDestination(.folder(folder)) }
        }
    }

    /// A chosen folder keeps a security-scoped bookmark, as a develop destination does, since the panel's grant ends
    /// when the app quits.
    func setImportDestination(_ destination: ImportDestination) {
        if case .folder(let folder) = destination { rememberDestination(folder) }
        importSettings.destination = destination
    }

    /// The import panel's Reset to defaults: the cull as it first was, on. Where rolls are made stays.
    func resetImportCull() {
        importSettings.cull = CullSettings()
        importSettings.isCulling = true
    }

    var isImportCullDefault: Bool { importSettings.cull == CullSettings() && importSettings.isCulling }
}

struct ImportedFrames: Equatable {
    let count: Int
    let folder: URL
    var folderCount: Int = 1

    /// Where the copied frames are: one folder's name, or the count of rolls when several days landed.
    var placeName: String {
        folderCount > 1 ? "\(folderCount) rolls" : folder.lastPathComponent
    }
}

/// One dated roll an import makes when organizing by day, or the single roll when organizing into one roll.
struct ImportBatch: Equatable {
    let folderName: String
    let frames: [ImportFrame]
}

/// One roll an import is currently copying into, shown on the Rolls page while copying is under way.
struct PendingImportRoll: Identifiable, Equatable {
    let folder: URL
    let name: String
    var done: Int
    let total: Int
    var covers: [CGImage] = []

    var id: URL { folder }
}

struct ImportStop: Equatable {
    let failure: String?
    let imported: ImportedFrames?
    /// Source frames already copied and verified in a roll folder during a stopped copy in this review.
    var landedDestinations: [ImportFrame.ID: URL] = [:]

    @MainActor var text: String {
        let kept = imported.map { imported in
            "\(RollModel.framesText(imported.count)) \(imported.count == 1 ? "is" : "are") in \(imported.placeName) already, "
                + "and Import copies only the rest"
        }
        return [failure, kept].compactMap { $0 }.joined(separator: ". ")
    }
}

typealias CopyKeepers = @Sendable ([URL], URL, @Sendable (URL, KeeperCopy.Outcome) async -> Void) async throws -> [KeeperCopy.Outcome]

enum ImportSession: Equatable {
    case idle
    case scanning(card: Card, done: Int, of: Int)
    case reviewing(ImportReview)
    case copying(ImportReview, folder: URL, done: Int, of: Int)
    case finished(card: Card, folder: URL, new: Int, of: Int)
    case failed(card: Card, message: String, imported: ImportedFrames? = nil)

    var card: Card? {
        switch self {
        case .idle: nil
        case .scanning(let card, _, _), .finished(let card, _, _, _), .failed(let card, _, _): card
        case .reviewing(let review), .copying(let review, _, _, _): review.card
        }
    }

    var isOpeningItsRoll: Bool {
        if case .finished = self { true } else { false }
    }

    /// The frames are being copied, or have just been: the import goes on behind the Rolls page.
    var isCopying: Bool {
        switch self {
        case .copying, .finished: true
        default: false
        }
    }
}

struct ImportFrame: Identifiable, Equatable {
    let id: String
    let frame: Frame?

    var name: String { Self.name(id) }

    static func name(_ path: String) -> String { ((path as NSString).lastPathComponent as NSString).deletingPathExtension }
}

enum ImportFilter: String, CaseIterable {
    case all
    case toImport = "import"
    case left
    case alreadyInRoll = "already"

    var title: String { title(isFolder: false) }

    func title(isFolder: Bool) -> String {
        switch self {
        case .all: "All"
        case .toImport: "To import"
        case .left: isFolder ? "Left in the folder" : "Left on the card"
        case .alreadyInRoll: "Already in a roll"
        }
    }

    func emptyText(leftPlace: String) -> String {
        switch self {
        case .all: "No frames to review"
        case .toImport: "No frames to import"
        case .left: "No frames left \(leftPlace)"
        case .alreadyInRoll: "No frames already in a roll"
        }
    }
}

enum ImportBadge: Equatable {
    case changedToImport
    case changedToLeft(place: String)
    case alreadyInRoll
    case removedFromRoll
    case reason(CullReason)
    /// The frame is one of a bracket the cull keeps whole, of this many frames.
    case bracket(count: Int)

    var text: String {
        switch self {
        case .changedToImport: "To import"
        case .changedToLeft(let place): "Left \(place)"
        case .alreadyInRoll: "Already in a roll"
        case .removedFromRoll: "Removed from a roll"
        case .reason(.failed): "Failed frame"
        case .reason(.softFocus): "Soft focus"
        case .reason(.eyesClosed): "Eyes closed"
        case .reason(.sameMoment(let keeper)): "Same moment as \(ImportFrame.name(keeper))"
        case .bracket(let count): "Bracket of \(count)"
        }
    }

    var symbol: String {
        switch self {
        case .changedToImport: "arrow.down.to.line"
        case .changedToLeft: "sdcard"
        case .alreadyInRoll: "film.stack"
        case .removedFromRoll: "trash"
        case .reason(.failed): "exclamationmark.circle"
        case .reason(.softFocus): "circle.dotted"
        case .reason(.eyesClosed): "eye.slash"
        case .reason(.sameMoment): "square.on.square"
        case .bracket: "rectangle.stack"
        }
    }

    init(match: AlreadyImportedMatch) {
        self = match.state == .removed ? .removedFromRoll : .alreadyInRoll
    }
}

struct ImportReview: Equatable {
    let card: Card
    let frames: [ImportFrame]
    let recordIssue: ImportHistoryStore.ReadIssue?
    private let inputs: [CullInput]
    let alreadyImported: [ImportFrame.ID: AlreadyImportedMatch]
    private(set) var verdicts: [ImportFrame.ID: CullVerdict] = [:]
    private(set) var leavesAlreadyInRoll = true
    private(set) var overrides: [ImportFrame.ID: Bool] = [:]
    private(set) var filter = ImportFilter.all
    private(set) var shown: [ImportFrame]
    /// The frames selected and their lead, by the rules the contact sheet shares (`MultiSelection`): one after an arrow
    /// or a plain click, several after a Command-click, a Shift-click, a Shift-arrow or Select All. A click on one of
    /// several, Space and their menu send them all one way.
    private var picked = MultiSelection<ImportFrame.ID>()
    /// The frame the arrows move from, the lead of the frames selected. Setting it leaves that frame alone selected.
    var selection: ImportFrame.ID? {
        get { picked.lead }
        set { picked.selectAlone(newValue) }
    }
    /// The frames selected, the lead among them.
    var selected: Set<ImportFrame.ID> { picked.items }
    var stop: ImportStop?
    /// The frames come from a folder chosen in the panel, not a card.
    var isFolder = false
    private var typedName: String?
    /// The roll's name follows the frames to import until the photographer edits it.
    var name: String {
        get { typedName ?? defaultName }
        set { typedName = newValue }
    }

    init(card: Card, frames inputs: [CullInput], headers: [Frame], settings: CullSettings, culling: Bool = true,
         isFolder: Bool = false, alreadyImported: [ImportFrame.ID: AlreadyImportedMatch] = [:],
         recordIssue: ImportHistoryStore.ReadIssue? = nil) {
        let byPath = Dictionary(headers.map { (Self.path(of: $0.url, on: card), $0) }) { first, _ in first }
        self.card = card
        frames = inputs.map { ImportFrame(id: $0.path, frame: byPath[$0.path]) }
        self.inputs = inputs
        self.isFolder = isFolder
        self.alreadyImported = alreadyImported
        self.recordIssue = recordIssue
        shown = frames
        judge(with: settings, culling: culling)
        if !alreadyImported.isEmpty {
            selection = frames.first { alreadyImported[$0.id] == nil }?.id
        }
    }

    /// The first new frame to import, then the first frame to import, then the source's first frame.
    var defaultName: String {
        let kept = inputs.lazy.filter { isKept($0.path) }
        let new = kept.filter { alreadyImported[$0.path] == nil }
        if !new.isEmpty { return Self.defaultName(firstCapture: new.compactMap(\.captureDate).min()) }
        return Self.defaultName(firstCapture: kept.isEmpty ? firstCaptureDate : firstKeptCaptureDate)
    }

    /// The first frame's day on the camera's clock, "2026-11-14"; today's without one.
    static func defaultName(firstCapture: Date?) -> String {
        dayName(for: firstCapture)
    }

    /// A frame's day on the camera's clock, "2026-11-14"; today's on the Mac's clock without one.
    static func dayName(for captureDate: Date?) -> String {
        // The camera's clock is recorded as if it were UTC.
        captureDate.map { $0.formatted(Date.ISO8601FormatStyle(timeZone: TimeZone(secondsFromGMT: 0)!).year().month().day()) }
            ?? Date().formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
    }

    /// The name as a folder takes it (`folderName(_:)`); the default when nothing is left.
    var folderName: String {
        let named = Self.folderName(typedName ?? "")
        return named.isEmpty ? defaultName : named
    }

    /// A roll's name as a folder takes it, for an import's roll and for Move to Roll > New Roll…: no slash or colon, no
    /// leading dot, trimmed; empty when nothing is left.
    static func folderName(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(cleaned.drop { $0 == "." })
    }

    /// Where frames not imported stay: "on the card", or "in the folder".
    var leftPlace: String { isFolder ? "in the folder" : "on the card" }

    static func path(of url: URL, on card: Card) -> String {
        let root = URL(fileURLWithPath: card.volume.canonicalPath).pathComponents.count
        return URL(fileURLWithPath: url.canonicalPath).pathComponents.dropFirst(root).joined(separator: "/")
    }

    private func defaultKept(_ id: ImportFrame.ID) -> Bool {
        if leavesAlreadyInRoll, alreadyImported[id] != nil { return false }
        return verdicts[id]?.keep ?? true
    }

    func isKept(_ id: ImportFrame.ID) -> Bool { overrides[id] ?? defaultKept(id) }

    func isChanged(_ id: ImportFrame.ID) -> Bool { isKept(id) != defaultKept(id) }

    /// The one badge a frame carries: where the photographer sent it, then whether it is already in a roll, then why the
    /// cull leaves it, then the bracket it is imported with. A frame of a bracket kept whole has no reason of the cull's,
    /// so its bracket shows unless the frame was sent by hand or is already in a roll, which say where it goes.
    func badge(_ id: ImportFrame.ID) -> ImportBadge? {
        if isChanged(id) { return isKept(id) ? .changedToImport : .changedToLeft(place: leftPlace) }
        if leavesAlreadyInRoll, let match = alreadyImported[id] { return ImportBadge(match: match) }
        if let reason = verdicts[id]?.reason { return .reason(reason) }
        return bracket(id).map { .bracket(count: $0.count) }
    }

    /// The bracket the cull keeps `id` in, whole (`CullSettings.keepsBracketsWhole`); `nil` with the cull off.
    func bracket(_ id: ImportFrame.ID) -> CullVerdict.Bracket? { verdicts[id]?.bracket }

    /// `frames` and every other frame of a bracket one of them is in, each once, in the order first met: what a click,
    /// Space or the menu sends, so a bracket kept whole goes to import, or stays, together.
    func withBrackets(_ frames: some Sequence<ImportFrame.ID>) -> [ImportFrame.ID] {
        var seen = Set<ImportFrame.ID>()
        return frames.flatMap { bracket($0)?.paths ?? [$0] }.filter { seen.insert($0).inserted }
    }

    mutating func setLeavesAlreadyInRoll(_ leaves: Bool) {
        guard leaves != leavesAlreadyInRoll else { return }
        leavesAlreadyInRoll = leaves
        show(filter)
    }

    var importCount: Int { frames.count { isKept($0.id) } }

    private func placement(_ id: ImportFrame.ID) -> ImportFilter {
        if isKept(id) { return .toImport }
        switch alreadyImported[id]?.state {
        case .inRoll, .notConnected: return .alreadyInRoll
        case .removed, nil: return .left
        }
    }

    func count(_ filter: ImportFilter) -> Int {
        filter == .all ? frames.count : frames.count { placement($0.id) == filter }
    }

    var filters: [ImportFilter] {
        let showMatches = filter == .alreadyInRoll || count(.alreadyInRoll) > 0
        return showMatches ? ImportFilter.allCases : [.all, .toImport, .left]
    }

    private var allInRollText: String {
        frames.count == 1 ? "The frame is already in a roll" : "All \(frames.count) frames are already in a roll"
    }

    var allFramesMatch: Bool { !frames.isEmpty && frames.allSatisfy { alreadyImported[$0.id] != nil } }

    var nothingNew: Bool { allFramesMatch && importCount == 0 }

    var nothingNewText: String? {
        guard nothingNew else { return nil }
        if alreadyImported.values.contains(where: { $0.state == .removed }) {
            return "Every frame is already in a roll or was removed from one."
        }
        return allInRollText + "."
    }

    private func countLines(alreadyInRoll: Int, includeZeroLeft: Bool) -> [String] {
        let kept = importCount
        let left = frames.count - kept - alreadyInRoll
        var lines = ["\(kept) to import"]
        if includeZeroLeft || left > 0 { lines.append("\(left) left \(leftPlace)") }
        if alreadyInRoll > 0 { lines.append("\(alreadyInRoll) already in a roll") }
        return lines
    }

    var summary: String {
        let alreadyInRoll = count(.alreadyInRoll)
        if alreadyInRoll > 0, alreadyInRoll == frames.count { return allInRollText }
        let lines = countLines(alreadyInRoll: alreadyInRoll, includeZeroLeft: false)
        if lines.count == 1 { return "All \(frames.count) to import" }
        return lines.joined(separator: ", ")
    }

    var tallyText: String {
        countLines(alreadyInRoll: count(.alreadyInRoll), includeZeroLeft: true).joined(separator: " · ")
    }

    var keepers: [ImportFrame] { frames.filter { isKept($0.id) } }

    var firstCaptureDate: Date? { inputs.compactMap(\.captureDate).min() }

    /// The earliest capture time among the frames to import, the roll's date.
    var firstKeptCaptureDate: Date? {
        inputs.lazy.filter { isKept($0.path) }.compactMap(\.captureDate).min()
    }

    /// The kept frames grouped into destination roll folders according to `organization`.
    /// When `parent` is provided, frames already copied into a different folder during a stopped copy in this review
    /// are excluded so changing organization, roll name, or destination does not create duplicate copies.
    /// Under `.byDay`, batches are ordered chronologically by their ISO-8601 day name (`YYYY-MM-DD`).
    func batches(organization: ImportOrganization, in parent: URL? = nil) -> [ImportBatch] {
        let landedDestinations = stop?.landedDestinations ?? [:]
        func includes(_ frame: ImportFrame, in folderName: String) -> Bool {
            guard let parent, let landed = landedDestinations[frame.id] else { return true }
            let destination = parent.appendingPathComponent(folderName, isDirectory: true)
            return landed.canonicalPath == destination.canonicalPath
        }
        switch organization {
        case .oneRoll:
            let name = folderName
            let kept = keepers.filter { includes($0, in: name) }
            return kept.isEmpty ? [] : [ImportBatch(folderName: name, frames: kept)]
        case .byDay:
            var byDay: [String: [ImportFrame]] = [:]
            var fallbackDay: String?
            for (frame, input) in zip(frames, inputs) where isKept(frame.id) {
                let day: String
                if let date = input.captureDate {
                    day = Self.dayName(for: date)
                } else {
                    let today = fallbackDay ?? Self.dayName(for: nil)
                    fallbackDay = today
                    day = today
                }
                if includes(frame, in: day) {
                    byDay[day, default: []].append(frame)
                }
            }
            return byDay.keys.sorted().map { ImportBatch(folderName: $0, frames: byDay[$0] ?? []) }
        }
    }

    var clash: String? { clash(organization: .oneRoll) }

    func clash(organization: ImportOrganization, in parent: URL? = nil) -> String? {
        for batch in batches(organization: organization, in: parent) {
            var names = Set<String>()
            if let found = batch.frames.first(where: { !names.insert($0.name.lowercased()).inserted }) {
                return found.name
            }
        }
        return nil
    }

    static func clashText(_ name: String) -> String { "Two frames to import are named \(name): leave one out" }

    func copyCount(organization: ImportOrganization, in parent: URL? = nil) -> Int {
        batches(organization: organization, in: parent).reduce(0) { $0 + $1.frames.count }
    }

    var canCopy: Bool { canCopy(organization: .oneRoll) }

    func canCopy(organization: ImportOrganization, in parent: URL? = nil) -> Bool {
        copyCount(organization: organization, in: parent) > 0 && clash(organization: organization, in: parent) == nil
    }

    /// Sends the frame the other way, and with it the rest of its bracket.
    mutating func toggle(_ id: ImportFrame.ID) {
        setKept(!isKept(id), for: [id])
        selection = id
    }

    // MARK: Several frames

    func isSelected(_ id: ImportFrame.ID) -> Bool { selected.contains(id) }

    /// The frames shown, by path, in their order: what a range runs over.
    private var shownIDs: [ImportFrame.ID] { shown.map(\.id) }

    /// The frames selected, in the order shown.
    var selectedFrames: [ImportFrame.ID] { picked.ordered(in: shownIDs) }

    /// The frames a menu opened on `id` acts on: the several selected when it is one of them, else it alone.
    func framesActedOn(from id: ImportFrame.ID) -> [ImportFrame.ID] { picked.acted(on: id, in: shownIDs) }

    /// A click on a frame. Plain, it sends the frame the other way, and with it the frames selected when it is one of
    /// several, which then all go where it goes; with Command the frame joins the frames selected or leaves them, and
    /// with Shift every frame shown from where the range starts to it is selected, neither changing where a frame goes.
    mutating func click(_ id: ImportFrame.ID, _ click: SelectionClick) {
        switch click {
        case .alone:
            guard selected.count > 1, selected.contains(id) else { return toggle(id) }
            setKept(!isKept(id), for: selected)
            picked.lead(with: id)
        case .toggle:
            picked.toggle(id, in: shownIDs)
        case .range:
            picked.selectRange(to: id, in: shownIDs)
        }
    }

    /// Sends `frames` to import, or leaves them at the source, each with the rest of its bracket.
    mutating func setKept(_ kept: Bool, for frames: some Sequence<ImportFrame.ID>) {
        for id in withBrackets(frames) {
            overrides[id] = kept
            if kept { stop?.landedDestinations.removeValue(forKey: id) }
        }
    }

    /// Space: the frame selected the other way, or the several selected all the way the lead goes.
    mutating func toggleSelected() {
        guard let lead = selection else { return }
        guard selected.count > 1 else { return toggle(lead) }
        setKept(!isKept(lead), for: selected)
    }

    /// Command-A: every frame shown.
    mutating func selectAll() {
        picked.selectAll(in: shownIDs)
    }

    mutating func show(_ filter: ImportFilter) {
        self.filter = filter
        shown = filter == .all ? frames : frames.filter { placement($0.id) == filter }
        if let selection, !shown.contains(where: { $0.id == selection }) {
            self.selection = nil
        } else {
            // The frames selected that the filter leaves out leave the selection; the lead stays.
            picked.keep(in: shownIDs)
        }
    }

    /// Judges every frame with `settings`. Turning off the cull clears its verdicts; the matches and overrides stay.
    mutating func judge(with settings: CullSettings, culling: Bool = true) {
        guard culling else {
            verdicts = [:]
            return
        }
        verdicts = Dictionary(Cull.verdicts(inputs, settings: settings).map { ($0.path, $0) }) { first, _ in first }
    }

    /// An arrow: the selection `offset` frames on among those shown; with Shift (`extending`), every frame from where
    /// the range starts to the frame reached.
    mutating func moveSelection(by offset: Int, extending: Bool = false) {
        guard !shown.isEmpty else { return }
        guard let selection, let index = shown.firstIndex(where: { $0.id == selection }) else {
            self.selection = shown.first?.id
            return
        }
        select(shown[min(max(0, index + offset), shown.count - 1)].id, extending: extending)
    }

    mutating func selectEnd(last: Bool, extending: Bool = false) {
        guard let target = last ? shown.last?.id : shown.first?.id else { return }
        select(target, extending: extending)
    }

    private mutating func select(_ target: ImportFrame.ID, extending: Bool) {
        guard extending, selection != nil else {
            selection = target
            return
        }
        picked.selectRange(to: target, in: shownIDs)
    }
}

extension RollModel {
    func canImport(_ card: Card) -> Bool { card.rawCount != nil && !isQuitting && !isDeveloping && importSession == .idle }

    func startImport(_ card: Card) {
        guard canImport(card), !onboarding.isPresented else { return }
        cards.removeAll { $0.id == card.id }
        beginImport(card, isFolder: false)
    }

    /// Imports the folder chosen in the panel as a card is imported: its frames are read and reviewed, then copied into
    /// a new roll. Its frames stay in it.
    func startImport(folder: URL) {
        guard !isQuitting, !isDeveloping, importSession == .idle else { return }
        beginImport(Card(volume: folder, name: folder.lastPathComponent, rawCount: nil), isFolder: true)
    }

    private func beginImport(_ card: Card, isFolder: Bool) {
        isImportSourceShown = false
        importNotice = nil
        importEjectTarget = importSourceVolume(card.volume).flatMap { volume in
            importVolumeID(volume).map { ImportEjectTarget(volume: volume, id: $0) }
        }
        importsFolder = isFolder
        maskEditor.reset()
        if requestedPage == .settings { requestedPage = .roll }
        importRun += 1
        let run = importRun
        importSession = .scanning(card: card, done: 0, of: card.rawCount ?? 0)
        let (counts, counter) = AsyncStream.makeStream(of: (done: Int, total: Int).self, bufferingPolicy: .bufferingNewest(1))
        let previousImport = importTask
        importTask = Task { [weak self] in
            let shown = Task { for await count in counts { self?.importScanned(count.done, of: count.total, run: run) } }
            async let headers = RollScanner.scan(card.volume)
            var result: Result<CardCull, Error>
            do {
                result = .success(try await CardCull.run(folder: card.volume) { counter.yield(($0, $1)) })
            } catch {
                result = .failure(error)
            }
            counter.finish()
            await shown.value
            let frames = await headers.frames
            await previousImport?.value
            guard let self, run == importRun else { return }
            var alreadyImported: [ImportFrame.ID: AlreadyImportedMatch] = [:]
            var recordIssue: ImportHistoryStore.ReadIssue?
            if case .success(let cull) = result {
                do {
                    (alreadyImported, recordIssue) = try await lookupImportedFrames(cull, headers: frames, on: card)
                } catch {
                    result = .failure(error)
                }
            }
            if Task.isCancelled { result = .failure(CancellationError()) }
            importScanEnded(result, headers: frames, alreadyImported: alreadyImported, recordIssue: recordIssue, run: run)
        }
    }

    private func lookupImportedFrames(_ cull: CardCull, headers: [Frame], on card: Card) async throws
        -> ([ImportFrame.ID: AlreadyImportedMatch], ImportHistoryStore.ReadIssue?) {
        // The session is already scanning, so no new move can start while this one finishes.
        await frameMoveTask?.value
        await finishRollRestorations()
        try Task.checkCancellation()
        let byPath = Dictionary(headers.map { (ImportReview.path(of: $0.url, on: card), $0) }) { first, _ in first }
        let candidates = cull.frames.map { input in
            ImportedFrameIndex.Candidate(id: input.path, url: card.volume.appendingPathComponent(input.path), info: byPath[input.path]?.info)
        }
        let history = importHistory, resolve = resolveImportRoll
        importLookupFrameCount = candidates.count
        defer {
            for removal in rollsForgottenDuringImportLookup.values { removal.apply() }
            rollsForgottenDuringImportLookup.removeAll()
            importLookupFrameCount = nil
        }
        while true {
            let rolls = bookmarks.rolls, notConnected = unavailableRolls
            let lookup = Task.detached(priority: .userInitiated) {
                let matches = try ImportedFrameIndex.findMatches(for: candidates, history: history, rolls: rolls,
                                                                notConnected: notConnected, resolve: resolve)
                return (matches, history.readIssue)
            }
            let result = await withTaskCancellationHandler {
                await lookup.result
            } onCancel: {
                lookup.cancel()
            }
            await finishRollRestorations()
            try Task.checkCancellation()
            let (matches, issue) = try result.get()
            let currentNames = Dictionary(uniqueKeysWithValues: bookmarks.rolls.map { ($0.id, $0.name) })
            guard Set(rolls.map(\.id)).isSuperset(of: currentNames.keys) else { continue }
            let currentMatches = matches.compactMapValues { match -> AlreadyImportedMatch? in
                guard let name = currentNames[match.rollID] else { return nil }
                return AlreadyImportedMatch(rollID: match.rollID, rollName: name, state: match.state)
            }
            return (currentMatches, issue)
        }
    }

    private func importScanned(_ done: Int, of total: Int, run: Int) {
        guard run == importRun, case .scanning(let card, _, _) = importSession else { return }
        importSession = .scanning(card: card, done: done, of: total)
    }

    private func importScanEnded(_ result: Result<CardCull, Error>, headers: [Frame],
                                 alreadyImported: [ImportFrame.ID: AlreadyImportedMatch],
                                 recordIssue: ImportHistoryStore.ReadIssue?, run: Int) {
        guard run == importRun, case .scanning(let card, _, _) = importSession else { return }
        switch result {
        case .success(let cull):
            if importsFolder, cull.frames.isEmpty {
                // A folder without raws gives no import, as it gives no roll (`open`).
                importSession = .idle
                importsFolder = false
                requestedPage = .rolls
                message = RollIssues.noFramesLine(folderName: card.name, unreadable: [])
                return
            }
            importSession = .reviewing(ImportReview(card: card, frames: cull.frames, headers: headers, settings: importSettings.cull,
                                                    culling: importSettings.isCulling, isFolder: importsFolder,
                                                    alreadyImported: alreadyImported, recordIssue: recordIssue))
        case .failure(let error) where error is CancellationError:
            importSession = .idle
        case .failure(let error):
            importSession = .failed(card: card, message: failureText(error, card: card))
        }
    }

    private func failureText(_ error: Error, card: Card) -> String {
        if !FileManager.default.fileExists(atPath: card.volume.path) { return Self.removedText(card, isFolder: importsFolder) }
        if importsFolder {
            if case .unreadable? = error as? CardCull.Failure { return "Argent may not read \(card.name)" }
            return "Argent could not read \(card.name)"
        }
        if case .unreadable? = error as? CardCull.Failure { return Self.mayNotReadText(card.name) }
        return "Argent could not read \(card.name)"
    }

    /// Close ends the review. A card with nothing new stays in File > Import Card without another offer.
    /// A copy under way goes on behind the Rolls page until its own Cancel stops it.
    func closeImport() {
        guard let card = importSession.card, !importSession.isCopying else { return }
        if !importsFolder, case .reviewing(let review) = importSession, review.nothingNew {
            importedCards.insert(card.volume.canonicalPath)
        }
        endImportScan()
        importSession = .idle
        importThumbnails.removeAll()
        if !importsFolder, FileManager.default.fileExists(atPath: card.volume.path) { offer(card, announce: false) }
    }

    @discardableResult
    func ejectReviewedSource() -> Task<Void, Never>? {
        guard case .reviewing(let review) = importSession, review.nothingNew, let target = importEjectTarget else { return nil }
        closeImport()
        return ejectImportSource(target)
    }

    func importCardRemoved(_ volume: URL) {
        let path = volume.canonicalPath
        if importNotice?.ejectable?.volume.canonicalPath == path { importNotice?.ejectable = nil }
        if importEjectTarget?.volume.canonicalPath == path { importEjectTarget = nil }
        guard let card = importSession.card, !importSession.isOpeningItsRoll,
              card.volume.canonicalPath == path || card.volume.canonicalPath.hasPrefix(path + "/")
        else { return }
        if case .copying = importSession { return cancelCopy() }
        let imported: ImportedFrames? = if case .reviewing(let review) = importSession { review.stop?.imported } else { nil }
        endImportScan()
        importSession = .failed(card: card, message: Self.removedText(card, isFolder: importsFolder), imported: imported)
    }

    func cancelCopy() {
        guard case .copying = importSession else { return }
        importTask?.cancel()
    }

    /// Import N frames: the frames to import are copied into their roll folder(s) behind the Rolls page, where the new
    /// roll(s) show them arriving; the review comes back if the copy stops.
    func startCopy() {
        guard !isQuitting, case .reviewing(let review) = importSession else { return }
        let card = review.card, parent = importParent()
        guard review.canCopy(organization: importSettings.organization, in: parent) else { return }
        let targets = review.batches(organization: importSettings.organization, in: parent).map { batch in
            ImportCopyTarget(folderName: batch.folderName,
                             folder: parent.appendingPathComponent(batch.folderName, isDirectory: true),
                             frameIDs: batch.frames.map(\.id),
                             raws: batch.frames.map { card.volume.appendingPathComponent($0.id) })
        }
        guard !targets.isEmpty else { return }
        if let same = targets.first(where: { $0.folder.canonicalPath == card.volume.canonicalPath }) {
            let hint = importSettings.organization == .byDay
                ? "\(same.folderName) is the folder the frames are in: choose another folder in Copy to"
                : "\(same.folderName) is the folder the frames are in: name the roll otherwise"
            reviewImport { $0.stop = ImportStop(failure: hint, imported: nil, landedDestinations: $0.stop?.landedDestinations ?? [:]) }
            return
        }
        let totalRaws = targets.reduce(0) { $0 + $1.raws.count }
        importRun += 1
        let run = importRun, copy = importsFolder && !Self.isOnCard(card.volume) ? folderKeeperCopy : keeperCopy
        let cardRoot = FolderIdentity(card.volume)
        importPendingRolls = targets.map { PendingImportRoll(folder: $0.folder, name: $0.folderName, done: 0, total: $0.raws.count) }
        importSession = .copying(review, folder: targets[0].folder, done: 0, of: totalRaws)
        requestedPage = .rolls
        importThumbnails.removeAll()
        readImportCovers(for: targets, run: run)
        importTask = Task { [weak self] in
            // The scope is the chosen folder's, through its bookmark; a folder named inside it carries none of its own.
            let accessing = parent.startAccessingSecurityScopedResource()
            defer { if accessing { parent.stopAccessingSecurityScopedResource() } }
            var completedTargets: [(ImportCopyTarget, [(URL, KeeperCopy.Outcome)])] = []
            var failedTarget: (ImportCopyTarget, [(URL, KeeperCopy.Outcome)], Error)?
            var totalDone = 0

            for (targetIndex, target) in targets.enumerated() {
                if Task.isCancelled {
                    failedTarget = (target, [], CancellationError())
                    break
                }
                if targetIndex > 0 {
                    self?.importCopyingFolder(target.folder, done: totalDone, run: run)
                }
                let (outcomes, reporter) = AsyncStream.makeStream(of: (URL, KeeperCopy.Outcome).self)
                let startTotal = totalDone
                let counted = Task {
                    var landed: [(URL, KeeperCopy.Outcome)] = []
                    for await (raw, outcome) in outcomes where outcome.isInFolder {
                        landed.append((raw, outcome))
                        self?.importCopied(startTotal + landed.count, targetIndex: targetIndex, targetDone: landed.count, run: run)
                    }
                    return landed
                }
                let result: Result<[KeeperCopy.Outcome], Error>
                do {
                    result = .success(try await copy(target.raws, target.folder) { raw, outcome in reporter.yield((raw, outcome)) })
                } catch {
                    result = .failure(error)
                }
                reporter.finish()
                let landed = await counted.value
                switch result {
                case .success(let targetOutcomes):
                    completedTargets.append((target, Array(zip(target.raws, targetOutcomes))))
                    totalDone = startTotal + targetOutcomes.count { $0.isInFolder }
                case .failure(let error):
                    failedTarget = (target, landed, error)
                }
                if failedTarget != nil { break }
            }

            guard let self, run == importRun, case .copying(let review, _, _, let total) = importSession else { return }
            if let (stoppedTarget, stoppedLanded, error) = failedTarget {
                var landedTargets = completedTargets
                if !stoppedLanded.isEmpty {
                    landedTargets.append((stoppedTarget, stoppedLanded))
                }
                await importCopyStopped(review, by: error, landed: landedTargets, failedFolder: stoppedTarget.folder,
                                        parent: parent, cardRoot: cardRoot)
            } else {
                await importCopyFinished(review, completed: completedTargets, parent: parent, of: total, run: run)
            }
        }
    }

    /// Whether `url` is on a mounted camera card, a volume with a DCIM folder of raws: an import from a folder there still
    /// never writes to the card.
    static func isOnCard(_ url: URL) -> Bool {
        guard let volume = try? url.resourceValues(forKeys: [.volumeURLKey]).volume else { return false }
        return CardScanner.isCardLike(volume) && CardScanner.card(on: volume) != nil
    }

    /// The roll's folder: the review's name in the folder Import makes its rolls in.
    func importFolder(for review: ImportReview) -> URL {
        importParent().appendingPathComponent(review.folderName, isDirectory: true)
    }

    /// The folder Import makes its rolls in: ~/Pictures/Argent, or the folder chosen, reached through its bookmark once
    /// the panel's grant has ended with the app.
    func importParent() -> URL {
        switch importSettings.destination {
        case .pictures:
            return Self.argentPictures
        case .folder(let folder):
            if FileManager.default.isWritableFile(atPath: folder.path) { return folder }
            guard let found = bookmarks.destination(atPath: folder.path) else { return folder }
            // The bookmark follows a folder renamed or moved since it was chosen.
            if found.canonicalPath != folder.canonicalPath { importSettings.destination = .folder(found) }
            return found
        }
    }

    static func picturesFolder(for review: ImportReview) -> URL {
        argentPictures.appendingPathComponent(review.folderName, isDirectory: true)
    }

    /// The covers of the frames being copied, from their sources' previews, for the new roll strip(s) on the Rolls page.
    private func readImportCovers(for targets: [ImportCopyTarget], run: Int) {
        importCovers = []
        let picks = targets.map { target in
            RollCoverStore.spread(target.raws.count, RollCoverStore.count).map { target.raws[$0] }
        }
        Task {
            let coversByTarget = await Task.detached(priority: .utility) {
                picks.map { raws in
                    raws.compactMap { raw -> CGImage? in
                        guard let info = try? ARWFrameInfo.read(from: raw), let preview = info.preview else { return nil }
                        return try? EmbeddedJPEG.image(at: preview, in: raw, maxPixelSize: RollCoverStore.pixelSize, orientation: info.orientation)
                    }
                }
            }.value
            guard run == importRun, case .copying = importSession else { return }
            importCovers = coversByTarget.first ?? []
            for (index, covers) in coversByTarget.enumerated() where importPendingRolls.indices.contains(index) {
                importPendingRolls[index].covers = covers
            }
        }
    }

    private func importCopyingFolder(_ folder: URL, done: Int, run: Int) {
        guard run == importRun, case .copying(let review, _, _, let total) = importSession else { return }
        importSession = .copying(review, folder: folder, done: done, of: total)
    }

    private func importCopied(_ done: Int, targetIndex: Int, targetDone: Int, run: Int) {
        guard run == importRun, case .copying(let review, let folder, _, let total) = importSession else { return }
        if importPendingRolls.indices.contains(targetIndex) {
            importPendingRolls[targetIndex].done = targetDone
        }
        importSession = .copying(review, folder: folder, done: done, of: total)
    }

    /// The copy is done, while the roll folder(s) are still reached: each joins the library as imported, with its covers,
    /// and the Rolls page says what came of it, offering to open a single roll and to eject the source.
    private func importCopyFinished(_ review: ImportReview, completed: [(ImportCopyTarget, [(URL, KeeperCopy.Outcome)])],
                                    parent: URL, of total: Int, run: Int) async {
        let card = review.card
        let new = completed.reduce(0) { $0 + $1.1.count { $0.1.isCopied } }
        let singleFolder = completed.count == 1 ? completed[0].0.folder : parent
        importSession = .finished(card: card, folder: singleFolder, new: new, of: total)
        importThumbnails.removeAll()
        var entries: [BookmarkStore.LibraryRoll] = []
        for (target, outcomes) in completed {
            let (entry, _) = await recordImportedFrames(outcomes, in: target.folder, folderName: target.folderName, review: review)
            if let entry { entries.append(entry) }
        }
        guard run == importRun else { return }
        let rollCount = max(entries.count, completed.count)
        let noticeFolder = rollCount == 1 ? (completed.first?.0.folder ?? parent) : parent
        let noticeRoll: UUID? = if entries.count == 1 {
            entries[0].id
        } else if let openID = openLibraryRoll?.id, entries.contains(where: { $0.id == openID }) {
            openID
        } else {
            nil
        }
        importNotice = ImportNotice(roll: noticeRoll, folder: noticeFolder,
                                    rollCount: rollCount, copied: total, left: review.count(.left),
                                    alreadyInRoll: review.count(.alreadyInRoll), source: card.name,
                                    isFolder: importsFolder, ejectable: importEjectTarget)
        importEjectTarget = nil
        importSession = .idle
        importCovers = []
        importPendingRolls = []
        if !importsFolder {
            importedCards.insert(card.volume.canonicalPath)
            if FileManager.default.fileExists(atPath: card.volume.path) { offer(card, announce: false) }
        }
        importsFolder = false
    }

    private func importCopyStopped(_ review: ImportReview, by error: Error,
                                   landed: [(ImportCopyTarget, [(URL, KeeperCopy.Outcome)])],
                                   failedFolder: URL, parent: URL, cardRoot: FolderIdentity?) async {
        var totalRecorded = 0
        var recordedFolders: [URL] = []
        var landedByFolder: [(URL, [ImportFrame.ID])] = []
        for (target, outcomes) in landed {
            let (_, recordedURLs) = await recordImportedFrames(outcomes, in: target.folder, folderName: target.folderName, review: review)
            if !recordedURLs.isEmpty {
                totalRecorded += recordedURLs.count
                recordedFolders.append(target.folder)
                let idByPath = Dictionary(zip(target.raws.map(\.canonicalPath), target.frameIDs)) { first, _ in first }
                let ids = recordedURLs.compactMap { idByPath[$0.canonicalPath] }
                if !ids.isEmpty { landedByFolder.append((target.folder, ids)) }
            }
        }
        importCovers = []
        importPendingRolls = []
        let card = review.card
        let imported: ImportedFrames? = if totalRecorded == 0 {
            nil
        } else if recordedFolders.count == 1 {
            ImportedFrames(count: totalRecorded, folder: recordedFolders[0], folderCount: 1)
        } else {
            ImportedFrames(count: totalRecorded, folder: parent, folderCount: recordedFolders.count)
        }
        let root = FolderIdentity(card.volume)
        guard root != nil, root == cardRoot else {
            importSession = .failed(card: card, message: Self.removedText(card, isFolder: importsFolder), imported: imported)
            return
        }
        let failure = error is CancellationError ? nil : Self.copyStopText(error, card: card, folder: failedFolder)
        var review = review
        var landedDestinations = review.stop?.landedDestinations ?? [:]
        for (folder, ids) in landedByFolder {
            for id in ids { landedDestinations[id] = folder }
        }
        review.stop = failure == nil && imported == nil && landedDestinations.isEmpty
            ? nil
            : ImportStop(failure: failure, imported: imported, landedDestinations: landedDestinations)
        importSession = .reviewing(review)
    }

    /// The folder's actual frames give the import its records, count and covers, even when its source has gone.
    private func recordImportedFrames(_ outcomes: [(URL, KeeperCopy.Outcome)], in folder: URL, folderName: String,
                                      review: ImportReview) async -> (BookmarkStore.LibraryRoll?, [URL]) {
        guard outcomes.contains(where: { $0.1.isInFolder }) else { return (nil, []) }
        isRecordingImport = true
        defer { isRecordingImport = false }
        let existing = bookmarks.roll(atPath: folder.path)?.id
        await frameMoveTask?.value
        let readFolder = libraryCoverReader
        let (read, copies) = await Task.detached(priority: .userInitiated) {
            let read = readFolder(folder)
            let copies = outcomes.compactMap { raw, outcome -> (URL, ImportedFrameFingerprint, String?)? in
                guard outcome.isInFolder,
                      let fingerprint = ImportedFrameFingerprint.read(from: folder.appendingPathComponent(raw.lastPathComponent))
                else { return nil }
                return (raw, fingerprint, outcome.sha256)
            }
            return (read, copies)
        }.value
        guard !copies.isEmpty else {
            if let existing, bookmarks.updateRoll(id: existing, { $0.count(raws: nil, shown: nil) }) != nil {
                library = bookmarks.rolls
            }
            return (nil, [])
        }
        let recordedURLs = copies.map(\.0)
        guard existing.map({ bookmarks.roll(id: $0) != nil }) ?? true,
              let entry = bookmarks.addRoll(folder, name: folderName, origin: .imported, source: review.card.name)
        else { return (nil, recordedURLs) }
        let id = entry.id
        importHistory.record(copies.map { ImportHistoryStore.Record(fingerprint: $0.1, sha256: $0.2, rollID: id) })
        let updated = bookmarks.updateRoll(id: id) {
            $0.count(raws: read?.frameCount ?? copies.count, shown: read?.shownFrameCount)
            $0.firstCapture = read?.firstCapture ?? $0.firstCapture
        }
        invalidateLibraryCovers(id)
        let covers = read?.covers ?? []
        rollCovers[id] = covers
        if !covers.isEmpty {
            let store = coverStore, generation = store.beginRead(for: id)
            Task.detached(priority: .utility) { store.keep(covers, for: id, generation: generation) }
        }
        unavailableRolls.remove(id)
        library = bookmarks.rolls
        return (updated, recordedURLs)
    }

    private static func copyStopText(_ error: Error, card: Card, folder: URL) -> String {
        let place = DevelopStatusText.abbreviated(folder)
        var frame: String?
        var failure = error as? KeeperCopy.Failure
        if let stopped = error as? KeeperCopy.Stopped {
            if case .conflict = stopped.outcome {
                return "\(place) already holds a different \(stopped.raw.lastPathComponent): move it away, then import again"
            }
            frame = ImportFrame.name(stopped.raw.lastPathComponent)
            if case .failed(let stoppedBy) = stopped.outcome { failure = stoppedBy }
        }
        switch failure {
        case .unreadable: return "Argent could not read \(frame.map { "\($0) on " } ?? "")\(card.name)"
        case .changedWhileRead: return "\(frame ?? "A frame") changed on \(card.name) while Argent copied it: import again"
        case .readBackMismatch: return "The copy of \(frame ?? "a frame") in \(place) does not match the frame on \(card.name): import again"
        case .unwritable(let reason): return "Argent could not write to \(place): \(reason)"
        case .folderOnCard: return "Argent never writes to the card: choose another folder in Copy to"
        case .sameName(let name): return ImportReview.clashText(ImportFrame.name(name))
        case nil: return "Argent could not copy the frames to \(place)"
        }
    }

    private func endImportScan() {
        importRun += 1
        importEjectTarget = nil
        importPendingRolls = []
        importTask?.cancel()
        // A replacement import and Quit still wait for a lookup that Close cancelled.
    }

    static func removedText(_ card: Card, isFolder: Bool = false) -> String {
        isFolder ? "\(card.name) was removed" : "Card \(card.name) was removed"
    }

    func reviewImport(_ change: (inout ImportReview) -> Void) {
        guard case .reviewing(var review) = importSession else { return }
        change(&review)
        importSession = .reviewing(review)
    }

    func importSettingsChanged(from old: ImportSettings) {
        guard importSettings.cull != old.cull || importSettings.isCulling != old.isCulling else { return }
        reviewImport { $0.judge(with: importSettings.cull, culling: importSettings.isCulling) }
    }
}

private struct ImportCopyTarget: Sendable {
    let folderName: String
    let folder: URL
    let frameIDs: [ImportFrame.ID]
    let raws: [URL]
}

/// A folder as `stat` finds it. A card pulled from its reader leaves its mount point another folder, or none, as its reads
/// fail, before macOS reports the unmount.
struct FolderIdentity: Equatable {
    let device: dev_t
    let inode: ino_t

    init?(_ folder: URL) {
        var info = stat()
        guard stat(folder.path, &info) == 0 else { return nil }
        (device, inode) = (info.st_dev, info.st_ino)
    }
}

private extension KeeperCopy.Outcome {
    var isInFolder: Bool {
        switch self {
        case .copied, .alreadyThere: true
        case .conflict, .failed: false
        }
    }

    var isCopied: Bool {
        if case .copied = self { true } else { false }
    }

    var sha256: String? {
        switch self {
        case .copied(let sha256), .alreadyThere(let sha256): sha256
        case .conflict, .failed: nil
        }
    }
}

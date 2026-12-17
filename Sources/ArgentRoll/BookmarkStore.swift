import Foundation

public final class BookmarkStore {
    public struct Recent: Sendable, Equatable, Codable, Identifiable {
        public var path: String
        public var name: String
        public var bookmark: Data
        public var opened: Date

        public var id: String { path }
    }

    public struct LibraryRoll: Sendable, Equatable, Codable, Identifiable {
        public enum Origin: String, Sendable, Codable {
            case imported
            case inPlace
        }

        public var id: UUID
        public var path: String
        public var name: String
        public var bookmark: Data
        public var origin: Origin
        public var source: String?
        public var volume: String?
        public var added: Date
        public var opened: Date?
        public var firstCapture: Date?
        public var frameCount: Int?
        public var shownFrameCount: Int?

        public var date: Date { firstCapture ?? added }

        public var framesShown: Int? { shownFrameCount ?? frameCount }

        public mutating func count(raws: Int?, shown: Int?) {
            frameCount = raws
            shownFrameCount = raws == nil || shown == raws ? nil : shown
        }
    }

    private struct Contents: Codable {
        var version = 1
        var recents: [Recent] = []
        var destinations: [Destination] = []
        var rolls: [LibraryRoll]?
        var pendingCoverRemovals: Set<UUID>?
    }

    private struct Destination: Codable {
        var path: String
        var resolvedPath: String?
        var bookmark: Data
        var usesSubfolderByRoll: [String: Bool]?
    }

    public static let keptRecents = 10
    public static let keptDestinations = 200

    public let file: URL
    private let creation: URL.BookmarkCreationOptions
    private let resolution: URL.BookmarkResolutionOptions
    var folderPath: @Sendable (LibraryRoll) -> String?
    private let canSave: Bool
    private var contents: Contents
    private var expiredCoverRemovals: Set<UUID> = []

    public init(file: URL = BookmarkStore.defaultFile, securityScoped: Bool = true) {
        self.file = file
        creation = securityScoped ? [.withSecurityScope] : []
        resolution = securityScoped ? [.withSecurityScope] : []
        let options = resolution.union([.withoutUI, .withoutMounting])
        folderPath = { Self.resolve($0.bookmark, options: options)?.url.canonicalPath }
        do {
            contents = try JSONDecoder().decode(Contents.self, from: Data(contentsOf: file))
            canSave = true
        } catch CocoaError.fileReadNoSuchFile {
            contents = Contents(rolls: [])
            canSave = true
        } catch {
            contents = Contents(rolls: [])
            canSave = false
        }
        if contents.rolls == nil {
            contents.rolls = contents.recents.reversed().filter { !Self.isVolumeRoot($0.path) }.map { recent in
                LibraryRoll(id: UUID(), path: recent.path, name: recent.name, bookmark: recent.bookmark, origin: .inPlace,
                            source: nil, volume: Self.volumeName(ofPath: recent.path), added: recent.opened, opened: recent.opened,
                            firstCapture: nil, frameCount: nil)
            }
            save()
        }
        if let pending = contents.pendingCoverRemovals {
            expiredCoverRemovals = pending.subtracting(rolls.lazy.map(\.id))
        }
        for index in contents.destinations.indices {
            guard var choices = contents.destinations[index].usesSubfolderByRoll else { continue }
            for (path, nested) in choices where path.hasPrefix("/") {
                guard let roll = rolls.first(where: { $0.path == path }) else { continue }
                choices[roll.id.uuidString] = choices[roll.id.uuidString] ?? nested
                choices.removeValue(forKey: path)
            }
            contents.destinations[index].usesSubfolderByRoll = choices
        }
    }

    public static var defaultFile: URL {
        ApplicationSupport.folder.appendingPathComponent("Bookmarks.json")
    }

    public var recents: [Recent] { contents.recents }

    /// Puts `folder` at the top of the recents. Call it while the app can reach the folder,
    /// since a security-scoped bookmark can only be made then. Returns whether it was kept.
    @discardableResult
    public func noteOpened(_ folder: URL, name: String? = nil, at date: Date = Date()) -> Bool {
        guard let bookmark = try? folder.bookmarkData(options: creation, includingResourceValuesForKeys: nil, relativeTo: nil)
        else { return false }
        let path = folder.canonicalPath
        contents.recents.removeAll { $0.path == path }
        contents.recents.insert(Recent(path: path, name: name ?? folder.lastPathComponent, bookmark: bookmark, opened: date),
                                at: 0)
        if contents.recents.count > Self.keptRecents { contents.recents.removeLast(contents.recents.count - Self.keptRecents) }
        save()
        return true
    }

    public func resolve(_ recent: Recent) -> URL? {
        guard let url = resolve(recent.bookmark) else { return nil }
        if url.isStale {
            let accessing = url.url.startAccessingSecurityScopedResource()
            defer { if accessing { url.url.stopAccessingSecurityScopedResource() } }
            if let index = contents.recents.firstIndex(where: { $0.path == recent.path }),
               let fresh = try? url.url.bookmarkData(options: creation, includingResourceValuesForKeys: nil, relativeTo: nil) {
                contents.recents[index].bookmark = fresh
                contents.recents[index].path = url.url.canonicalPath
                save()
            }
        }
        return url.url
    }

    public func clearRecents() {
        contents.recents.removeAll()
        save()
    }

    @discardableResult
    public func removeRecent(path: String) -> Bool {
        let key = path.canonicalPath
        let count = contents.recents.count
        contents.recents.removeAll { $0.path == path || $0.path == key }
        guard contents.recents.count != count else { return false }
        save()
        return true
    }

    public var rolls: [LibraryRoll] { contents.rolls ?? [] }

    public func roll(id: UUID) -> LibraryRoll? { rolls.first { $0.id == id } }

    public func roll(atPath path: String) -> LibraryRoll? {
        let key = path.canonicalPath
        return rolls.first { $0.path == path || $0.path == key }
    }

    private static func indexOfFolder(at path: String, in rolls: [LibraryRoll], resolve: (LibraryRoll) -> String?) -> Int? {
        rolls.firstIndex { $0.path == path }
            ?? rolls.firstIndex { resolve($0) == path }
    }

    @discardableResult
    public func addRoll(_ folder: URL, name: String? = nil, origin: LibraryRoll.Origin, source: String? = nil,
                        at date: Date = Date()) -> LibraryRoll? {
        guard let bookmark = try? folder.bookmarkData(options: creation, includingResourceValuesForKeys: nil, relativeTo: nil)
        else { return nil }
        let path = folder.canonicalPath
        var rolls = contents.rolls ?? []
        if let index = Self.indexOfFolder(at: path, in: rolls, resolve: folderPath) {
            rolls[index].path = path
            rolls[index].volume = Self.volumeName(ofPath: path)
            rolls[index].bookmark = bookmark
            if origin == .imported {
                rolls[index].origin = .imported
                rolls[index].source = source ?? rolls[index].source
            }
            contents.rolls = rolls
            save()
            return rolls[index]
        }
        let roll = LibraryRoll(id: UUID(), path: path, name: name ?? folder.lastPathComponent, bookmark: bookmark, origin: origin,
                               source: source, volume: Self.volumeName(ofPath: path), added: date, opened: nil,
                               firstCapture: nil, frameCount: nil)
        rolls.append(roll)
        contents.rolls = rolls
        save()
        return roll
    }

    @discardableResult
    public func updateRoll(id: UUID, _ change: (inout LibraryRoll) -> Void) -> LibraryRoll? {
        guard var rolls = contents.rolls, let index = rolls.firstIndex(where: { $0.id == id }) else { return nil }
        change(&rolls[index])
        rolls[index].id = id
        contents.rolls = rolls
        save()
        return rolls[index]
    }

    @discardableResult
    public func removeRoll(id: UUID, deferringCoverRemoval: Bool = false) -> Bool {
        guard var rolls = contents.rolls, let index = rolls.firstIndex(where: { $0.id == id }) else { return false }
        rolls.remove(at: index)
        contents.rolls = rolls
        if deferringCoverRemoval {
            if contents.pendingCoverRemovals == nil { contents.pendingCoverRemovals = [] }
            contents.pendingCoverRemovals?.insert(id)
        }
        save()
        return true
    }

    public nonisolated(nonsending) func sweepExpiredCovers(in store: RollCoverStore) async {
        guard !expiredCoverRemovals.isEmpty else { return }
        let cleared = await store.removeExpired(expiredCoverRemovals)
        guard !cleared.isEmpty else { return }
        clearPendingCoverRemovals(cleared)
        save()
    }

    private func clearPendingCoverRemovals(_ ids: Set<UUID>) {
        expiredCoverRemovals.subtract(ids)
        contents.pendingCoverRemovals?.subtract(ids)
        if contents.pendingCoverRemovals?.isEmpty == true { contents.pendingCoverRemovals = nil }
    }

    @concurrent private static func containsFolder(_ entry: LibraryRoll, in rolls: [LibraryRoll],
                                                   resolve: @Sendable (LibraryRoll) -> String?) async -> Bool {
        let path = entry.path.canonicalPath
        if rolls.contains(where: { $0.path == path }) { return true }
        guard let current = resolve(entry) else { return false }
        return indexOfFolder(at: current, in: rolls, resolve: resolve) != nil
    }

    public nonisolated(nonsending) func restoreRoll(_ entry: LibraryRoll, recent: Recent?) async -> Bool {
        while !rolls.isEmpty {
            let snapshot = rolls
            guard !snapshot.contains(where: { $0.id == entry.id || $0.path == entry.path }) else { return false }
            let duplicate = await Self.containsFolder(entry, in: snapshot, resolve: folderPath)
            guard snapshot.elementsEqual(rolls, by: {
                $0.id == $1.id && $0.path == $1.path && $0.bookmark == $1.bookmark
            }) else { continue }
            if duplicate { return false }
            break
        }
        var restored = rolls
        let slot = restored.firstIndex { $0.added > entry.added } ?? restored.endIndex
        restored.insert(entry, at: slot)
        contents.rolls = restored
        clearPendingCoverRemovals([entry.id])
        if let recent, recent.path == entry.path, !recents.contains(where: { $0.path == recent.path }) {
            let index = recents.firstIndex { $0.opened < recent.opened } ?? recents.endIndex
            contents.recents.insert(recent, at: index)
            if recents.count > Self.keptRecents { contents.recents.removeLast() }
        }
        save()
        return true
    }

    public var folderResolver: @Sendable (LibraryRoll) -> URL? {
        let options = resolution.union([.withoutUI, .withoutMounting])
        return { Self.readableFolder($0.bookmark, options: options) }
    }

    public nonisolated(nonsending) func unavailableRolls(in rolls: [LibraryRoll]) async -> Set<UUID> {
        let resolve = folderResolver
        let probe = Task.detached(priority: .utility) {
            var unavailable: Set<UUID> = []
            for roll in rolls {
                if Task.isCancelled { break }
                if resolve(roll) == nil { unavailable.insert(roll.id) }
            }
            return unavailable
        }
        return await withTaskCancellationHandler {
            await probe.value
        } onCancel: {
            probe.cancel()
        }
    }

    private static func readableFolder(_ bookmark: Data, options: URL.BookmarkResolutionOptions) -> URL? {
        var stale = false
        guard let folder = try? URL(resolvingBookmarkData: bookmark, options: options,
                                    relativeTo: nil, bookmarkDataIsStale: &stale), folder.isFileURL else { return nil }
        let accessing = folder.startAccessingSecurityScopedResource()
        defer { if accessing { folder.stopAccessingSecurityScopedResource() } }
        var isDirectory: ObjCBool = false
        let files = FileManager.default
        let readable = files.fileExists(atPath: folder.path, isDirectory: &isDirectory) && isDirectory.boolValue
            && files.isReadableFile(atPath: folder.path) && files.isExecutableFile(atPath: folder.path)
        return readable ? folder : nil
    }

    public func resolve(_ roll: LibraryRoll) -> URL? {
        guard let url = resolve(roll.bookmark) else { return nil }
        if url.isStale || roll.path != url.url.canonicalPath {
            let accessing = url.url.startAccessingSecurityScopedResource()
            defer { if accessing { url.url.stopAccessingSecurityScopedResource() } }
            if let fresh = try? url.url.bookmarkData(options: creation, includingResourceValuesForKeys: nil, relativeTo: nil) {
                updateRoll(id: roll.id) {
                    $0.bookmark = fresh
                    $0.path = url.url.canonicalPath
                    $0.volume = Self.volumeName(ofPath: $0.path)
                }
            }
        }
        return url.url
    }

    public static func isVolumeRoot(_ path: String) -> Bool {
        let components = URL(fileURLWithPath: path).pathComponents
        return components.count == 3 && components[1] == "Volumes"
    }

    static func volumeName(ofPath path: String) -> String? {
        let components = URL(fileURLWithPath: path).pathComponents
        guard components.count > 2, components[1] == "Volumes" else { return nil }
        return components[2]
    }

    @discardableResult
    public func rememberDestination(_ folder: URL, forRoll roll: URL? = nil, usesSubfolder: Bool = false) -> Bool {
        guard let bookmark = try? folder.bookmarkData(options: creation, includingResourceValuesForKeys: [.fileIdentifierKey], relativeTo: nil)
        else { return false }
        let path = folder.canonicalPath
        var choices = contents.destinations.last { $0.path == path }?.usesSubfolderByRoll ?? [:]
        if let roll { choices[subfolderChoiceKey(for: roll)] = usesSubfolder }
        contents.destinations.removeAll { $0.path == path }
        contents.destinations.append(Destination(path: path, bookmark: bookmark, usesSubfolderByRoll: choices.isEmpty ? nil : choices))
        if contents.destinations.count > Self.keptDestinations {
            contents.destinations.removeFirst(contents.destinations.count - Self.keptDestinations)
        }
        save()
        return true
    }

    public func usedSubfolder(_ folder: URL, forRoll roll: URL) -> Bool? {
        let path = folder.canonicalPath
        return contents.destinations.last { $0.path == path }?.usesSubfolderByRoll?[subfolderChoiceKey(for: roll)]
    }

    private func subfolderChoiceKey(for folder: URL) -> String {
        let path = folder.canonicalPath
        return rolls.first { $0.path == path }?.id.uuidString ?? path
    }

    public func destination(atPath path: String, in parent: URL? = nil) -> URL? {
        let key = path.canonicalPath
        guard let index = contents.destinations.lastIndex(where: { $0.path == key })
                ?? contents.destinations.lastIndex(where: { $0.resolvedPath == key }) else { return nil }
        let kept = contents.destinations[index]
        guard let resolved = resolve(kept.bookmark) else { return nil }
        var folder = resolved.url
        if resolved.isStale {
            let accessingParent = parent?.startAccessingSecurityScopedResource() == true
            defer { if accessingParent { parent?.stopAccessingSecurityScopedResource() } }
            let target = parent.flatMap { renamedChild(in: $0, resolved: resolved.url, bookmark: kept.bookmark) } ?? resolved.url
            let accessing = target.startAccessingSecurityScopedResource()
            defer { if accessing { target.stopAccessingSecurityScopedResource() } }
            folder = target
            if let fresh = try? target.bookmarkData(options: creation, includingResourceValuesForKeys: [.fileIdentifierKey], relativeTo: nil) {
                contents.destinations[index].bookmark = fresh
                if target != resolved.url { folder = resolve(fresh)?.url ?? target }
            }
        }
        let current = folder.canonicalPath
        let movedTo = current == kept.path ? nil : current
        if resolved.isStale || kept.resolvedPath != movedTo {
            contents.destinations[index].resolvedPath = movedTo
            save()
        }
        return folder
    }

    /// macOS can resolve a stale bookmark to a new directory at the old path. Look for the original in the granted parent.
    private func renamedChild(in parent: URL, resolved: URL, bookmark: Data) -> URL? {
        let keys: Set<URLResourceKey> = [.fileIdentifierKey, .volumeUUIDStringKey]
        guard resolved.deletingLastPathComponent().canonicalPath == parent.canonicalPath,
              let original = URL.resourceValues(forKeys: keys, fromBookmarkData: bookmark),
              let id = original.fileIdentifier, let current = try? resolved.resourceValues(forKeys: keys),
              current.fileIdentifier != id, current.volumeUUIDString == original.volumeUUIDString else { return nil }
        let childKeys: Set<URLResourceKey> = [.isDirectoryKey, .fileIdentifierKey]
        let children = try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: Array(childKeys))
        return children?.first { child in
            let values = try? child.resourceValues(forKeys: childKeys)
            return values?.isDirectory == true && values?.fileIdentifier == id
        }
    }

    private func resolve(_ bookmark: Data) -> (url: URL, isStale: Bool)? {
        Self.resolve(bookmark, options: resolution.union(.withoutUI))
    }

    private static func resolve(_ bookmark: Data, options: URL.BookmarkResolutionOptions) -> (url: URL, isStale: Bool)? {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: options,
                                 relativeTo: nil, bookmarkDataIsStale: &stale)
        else { return nil }
        return (url, stale)
    }

    private func save() {
        guard canSave else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(contents).write(to: file, options: .atomic)
        } catch {
        }
    }
}

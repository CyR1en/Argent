import ArgentCore
import Foundation

public struct PatchStore: Sendable {
    public static let folderName = "Patches/v1"
    public static let fileExtension = "argentpatch"
    public static let packExtension = "argentpatches"
    public static let orphanAge = MaskRasterStore.orphanAge
    public static let temporaryAge = MaskRasterStore.temporaryAge
    public static let cacheBytes = 128 << 20
    static let packMagic = Data("ARGENT-PATCHES-1\n".utf8)

    public let library: URL
    public let folder: URL
    private static let kind = ContentStore.Kind(folderName: folderName, fileExtension: fileExtension, packMagic: packMagic)
    var content: ContentStore { ContentStore(library: library, kind: Self.kind) }

    public init(library: URL) {
        self.library = library
        folder = library.appendingPathComponent(Self.folderName, isDirectory: true)
    }

    public enum Failure: Error, Sendable, Equatable, LocalizedError, CustomStringConvertible {
        case missing(PatchID)
        case damaged(PatchID)
        case unwritable(String)
        case notAPack(String)

        public var errorDescription: String? {
            switch self {
            case .missing(let id): return "A removal’s pixels (\(id.hex.prefix(12))) are missing from the library"
            case .damaged(let id): return "A removal’s pixels (\(id.hex.prefix(12))) are damaged"
            case .unwritable(let why): return "A removal’s pixels could not be saved: \(why)"
            case .notAPack(let name): return "\(name) is not a patch pack this build reads"
            }
        }
        public var description: String { errorDescription ?? "A removal’s pixels cannot be used" }
    }

    private static func inOwnWords<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch let failure as ContentStore.Failure {
            switch failure {
            case .unwritable(let why): throw Failure.unwritable(why)
            case .notAPack(let name): throw Failure.notAPack(name)
            }
        }
    }

    public func url(for id: PatchID) -> URL { content.url(for: id.hex) }

    public func contains(_ id: PatchID) -> Bool { content.contains(id.hex) }

    public func missing(_ refs: [PatchRef]) -> [PatchRef] {
        var seen = Set<PatchID>()
        return refs.filter { seen.insert($0.id).inserted && (try? load($0)) == nil }
    }

    public func keepAlive(_ ids: [PatchID]) { content.keepAlive(ids.map(\.hex)) }

    @discardableResult
    public func store(_ patch: RemovalPatch) throws -> PatchRef {
        let ref = patch.ref
        if keepIfSound(ref) { return ref }
        let file: Data
        do { file = try patch.encoded() } catch { throw Failure.unwritable("its pixels could not be packed") }
        try durableWrite(file, for: ref.id)
        return ref
    }

    public func load(_ ref: PatchRef) throws -> RemovalPatch {
        let file = url(for: ref.id)
        guard FileManager.default.fileExists(atPath: file.path) else { throw Failure.missing(ref.id) }
        guard let data = try? Data(contentsOf: file) else { throw Failure.damaged(ref.id) }
        guard !data.isEmpty else { throw Failure.missing(ref.id) }
        guard let patch = try? RemovalPatch(decoding: data), patch.ref == ref else { throw Failure.damaged(ref.id) }
        return patch
    }

    private func keepIfSound(_ ref: PatchRef) -> Bool {
        content.keepIfSound(ref.id.hex) { (try? load(ref)) != nil }
    }

    private func durableWrite(_ file: Data, for id: PatchID) throws {
        try Self.inOwnWords { try ContentStore.durableWrite(file, to: url(for: id), library: library, fault: .rasterBeforeRename) }
    }

    public func source() -> any RemovalPatchSource { Cache(self) }

    public static func byteCount(of ref: PatchRef) -> Int {
        ref.width * ref.height * (3 * MemoryLayout<Float16>.size + 2)
    }

    public final class Cache: RemovalPatchSource, @unchecked Sendable {
        public let store: PatchStore
        public let maximumBytes: Int
        private let lock = NSLock()
        private var held: [PatchRef: (patch: RemovalPatch, used: UInt64)] = [:]
        private var bytes = 0
        private var uses: UInt64 = 0

        public init(_ store: PatchStore, maximumBytes: Int = PatchStore.cacheBytes) {
            self.store = store
            self.maximumBytes = maximumBytes
        }

        public var residentBytes: Int { lock.withLock { bytes } }

        public func patch(_ ref: PatchRef) -> RemovalPatch? {
            let kept: RemovalPatch? = lock.withLock {
                guard let entry = held[ref] else { return nil }
                uses += 1
                held[ref] = (entry.patch, uses)
                return entry.patch
            }
            if let kept {
                if store.contains(ref.id) { return kept }
                lock.withLock { drop(ref) }
                return nil
            }
            guard let loaded = try? store.load(ref) else { return nil }
            let size = PatchStore.byteCount(of: ref)
            guard size <= maximumBytes else { return loaded }
            lock.withLock {
                drop(ref)
                uses += 1
                held[ref] = (loaded, uses)
                bytes += size
                while bytes > maximumBytes, let oldest = held.min(by: { $0.value.used < $1.value.used })?.key { drop(oldest) }
            }
            return loaded
        }

        public func trim() {
            lock.withLock {
                held.removeAll()
                bytes = 0
            }
        }

        private func drop(_ ref: PatchRef) {
            guard held.removeValue(forKey: ref) != nil else { return }
            bytes -= PatchStore.byteCount(of: ref)
        }
    }

    public func writePack(_ refs: [PatchRef], to url: URL) throws { try writePack(refs, to: url, fault: nil) }

    func writePack(_ refs: [PatchRef], to url: URL, fault: MaskWriteFault?) throws {
        var unique: [PatchRef] = [], seen = Set<PatchID>()
        for ref in refs where seen.insert(ref.id).inserted { unique.append(ref) }
        let byName = Dictionary(uniqueKeysWithValues: unique.map { ($0.id.hex, $0) })
        try Self.inOwnWords {
            try content.writePack(unique.map(\.id.hex), to: url, fault: fault) { hex in _ = try load(byName[hex]!) }
        }
    }

    public static func packEntries(at url: URL) throws -> [(id: PatchID, length: Int)]? {
        try inOwnWords { try ContentStore.packEntries(at: url, magic: packMagic) }?.map { (PatchID(hex: $0.hex)!, $0.length) }
    }

    public struct PackImport: Sendable, Equatable {
        public var added: [PatchID] = []
        public var damaged: [PatchID] = []
    }

    @discardableResult
    public func importPack(from url: URL, wanted: Set<PatchID>? = nil) throws -> PackImport {
        var result = PackImport()
        _ = try Self.inOwnWords {
            try content.readPack(at: url, wanted: wanted.map { Set($0.map(\.hex)) }) { hex, blob in
                let id = PatchID(hex: hex)!
                guard let patch = try? RemovalPatch(decoding: blob), patch.identity == id else { result.damaged.append(id); return }
                if keepIfSound(patch.ref) { return }
                try durableWrite(blob, for: id)
                result.added.append(id)
            }
        }
        return result
    }

    public struct Sweep: Sendable, Equatable {
        public var removed: [String] = []
        public var skipped: String?
    }

    public static func sweep(library: URL, keeping: Set<PatchID> = [], now: Date = Date()) -> Sweep {
        let named: Set<PatchID>
        do { named = try namedPatches(in: library) } catch {
            return Sweep(skipped: "a recipe in the library could not be read: \(error.localizedDescription)")
        }
        return Sweep(removed: PatchStore(library: library).collectGarbage(keeping: named.union(keeping), now: now))
    }

    public static func namedPatches(in library: URL) throws -> Set<PatchID> {
        try RecipeWriter.namedAssetIDs(in: library) { recipe in
            RecipeWriter.patchRefs(of: recipe).map(\.id)
        }
    }

    public func collectGarbage(keeping live: Set<PatchID>, now: Date = Date()) -> [String] {
        content.collectGarbage(keeping: Set(live.map(\.hex)), orphanAge: Self.orphanAge, temporaryAge: Self.temporaryAge, now: now)
    }
}

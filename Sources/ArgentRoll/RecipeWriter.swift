import ArgentCore
import CryptoKit
import Foundation

public actor RecipeWriter {
    public static let shared = RecipeWriter()

    public enum Failure: Error, LocalizedError {
        case sourceChanged(Recipe)
        case sourceIdentity
        case conflict(String)
        case unsafeLineage
        case missingRaster(RasterID)
        case missingPatch(PatchID)

        public var errorDescription: String? {
            switch self {
            case .sourceChanged:
                return "The RAW changed since these adjustments were saved. Reapply Adjustments to attach them to this image."
            case .sourceIdentity: return "The RAW could not be verified for saving. Try again when it is available."
            case .conflict(let reason): return "The saved recipe conflicts with another edit: \(reason). Both records have been preserved."
            case .unsafeLineage: return "The recipe has an invalid edit lineage. It has been preserved."
            case .missingRaster(let id):
                return "A mask’s selection (\(id.hex.prefix(12))) is not in the library, so these adjustments were not saved. Remove the mask or make its selection again."
            case .missingPatch(let id):
                return "A removal’s pixels (\(id.hex.prefix(12))) are not in the library, so these adjustments were not saved. Delete the removal and remove the object again."
            }
        }
    }

    private struct Binding: Codable {
        var sha256: String
        var lineage: String
    }
    private struct Pending: Sendable {
        var recipe: Recipe
        var frame: Frame
        var library: URL
        var isReceipt = false
    }
    private let digests: SourceDigests
    private var pending: [String: Pending] = [:]

    public init(digests: SourceDigests = .shared) { self.digests = digests }

    public static func rasterRefs(of recipe: Recipe) -> [RasterRef] {
        (recipe.manual?.adjustments.masks.rasters ?? []) + (recipe.heldManual?.adjustments.masks.rasters ?? [])
    }

    public static func patchRefs(of recipe: Recipe) -> [PatchRef] {
        ((recipe.manual?.adjustments.removals ?? []) + (recipe.heldManual?.adjustments.removals ?? [])).patches
    }

    static func namedAssetIDs<ID: Hashable>(in library: URL, extracting ids: (Recipe) -> [ID]) throws -> Set<ID> {
        let manager = FileManager.default
        let top: [URL]
        do { top = try manager.contentsOfDirectory(at: library, includingPropertiesForKeys: nil) }
        catch CocoaError.fileReadNoSuchFile { return [] }
        var files = top.filter { $0.pathExtension == Recipe.fileExtension }

        let manual = library.appendingPathComponent("ManualDevelopment/v2", isDirectory: true)
        let hasJournal: Bool
        do { hasJournal = try manual.checkResourceIsReachable() }
        catch CocoaError.fileReadNoSuchFile { hasJournal = false }
        if hasJournal {
            var traversalError: Error?
            guard let walker = manager.enumerator(at: manual, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
                                                  errorHandler: { _, error in
                traversalError = error
                return false
            }) else {
                throw traversalError ?? CocoaError(.fileReadUnknown, userInfo: [NSURLErrorKey: manual])
            }
            for case let url as URL in walker {
                if url.lastPathComponent == "Bindings" { walker.skipDescendants(); continue }
                guard let isRegularFile = try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile else {
                    throw CocoaError(.fileReadUnknown, userInfo: [NSURLErrorKey: url])
                }
                if isRegularFile, url.pathExtension == "json" { files.append(url) }
            }
            if let traversalError { throw traversalError }
        }
        var named = Set<ID>()
        for file in files {
            let recipe = try Recipe.decodeStrict(Data(contentsOf: file))
            named.formUnion(ids(recipe))
        }
        return named
    }

    private func requireRasters(_ recipe: Recipe, frame: Frame, library: URL) throws {
        let refs = Self.rasterRefs(of: recipe)
        guard !refs.isEmpty else { return }
        let store = MaskRasterStore(library: library)
        var lacking = store.missing(refs)
        if !lacking.isEmpty {
            _ = try? store.importPack(from: RecipeStore.masksBesideRaw(frame.url), wanted: Set(lacking.map(\.id)))
            lacking = store.missing(lacking)
        }
        if let lost = lacking.first { throw Failure.missingRaster(lost.id) }
    }

    private func requirePatches(_ recipe: Recipe, frame: Frame, library: URL) throws {
        let refs = Self.patchRefs(of: recipe)
        guard !refs.isEmpty else { return }
        let store = PatchStore(library: library)
        var lacking = store.missing(refs)
        if !lacking.isEmpty {
            _ = try? store.importPack(from: RecipeStore.patchesBesideRaw(frame.url), wanted: Set(lacking.map(\.id)))
            lacking = store.missing(lacking)
        }
        if let lost = lacking.first { throw Failure.missingPatch(lost.id) }
    }

    private func restoreRasters(for recipe: Recipe, frame: Frame, library: URL) {
        let store = MaskRasterStore(library: library)
        restore(Self.rasterRefs(of: recipe), id: \.id, missing: store.missing,
                importPack: { _ = try store.importPack(from: RecipeStore.masksBesideRaw(frame.url), wanted: $0) },
                keepAlive: store.keepAlive)
    }

    private func restorePatches(for recipe: Recipe, frame: Frame, library: URL) {
        let store = PatchStore(library: library)
        restore(Self.patchRefs(of: recipe), id: \.id, missing: store.missing,
                importPack: { _ = try store.importPack(from: RecipeStore.patchesBesideRaw(frame.url), wanted: $0) },
                keepAlive: store.keepAlive)
    }

    private func restore<Ref, ID: Hashable>(_ refs: [Ref], id: KeyPath<Ref, ID>,
                                           missing: ([Ref]) -> [Ref], importPack: (Set<ID>) throws -> Void,
                                           keepAlive: ([ID]) -> Void) {
        guard !refs.isEmpty else { return }
        let lacking = missing(refs)
        if !lacking.isEmpty {
            try? importPack(Set(lacking.map { $0[keyPath: id] }))
        }
        keepAlive(refs.map { $0[keyPath: id] })
    }

    private func publishPacks(_ recipe: Recipe, for frame: Frame, library: URL) -> Bool {
        let seeds = Self.rasterRefs(of: recipe), patches = Self.patchRefs(of: recipe)
        do {
            if !seeds.isEmpty {
                try MaskRasterStore(library: library).writePack(seeds, to: RecipeStore.masksBesideRaw(frame.url), fault: .packBesideRaw)
            }
            if !patches.isEmpty {
                try PatchStore(library: library).writePack(patches, to: RecipeStore.patchesBesideRaw(frame.url), fault: .packBesideRaw)
            }
            return true
        } catch { return false }
    }

    public static func journalURL(sha256: String, lineage: String, library: URL = RecipeStore.defaultLibrary) -> URL {
        library.appendingPathComponent("ManualDevelopment/v2", isDirectory: true)
            .appendingPathComponent(sha256, isDirectory: true).appendingPathComponent(lineage).appendingPathExtension("json")
    }

    private func key(_ frame: Frame, _ library: URL) -> String { library.canonicalPath + "|" + frame.url.canonicalPath }
    private func bindingURL(_ frame: Frame, _ library: URL) -> URL {
        let pathHash = SHA256.hash(data: Data(frame.url.canonicalPath.utf8)).map { String(format: "%02x", $0) }.joined()
        return library.appendingPathComponent("ManualDevelopment/v2/Bindings", isDirectory: true)
            .appendingPathComponent(pathHash).appendingPathExtension("json")
    }

    public func load(for frame: Frame, library: URL? = nil) throws -> Recipe? {
        let library = library ?? RecipeStore.defaultLibrary
        let verified = try digests.digest(of: frame.url)
        let recipe: Recipe?
        do { recipe = try read(frame, verified: verified, library: library) }
        catch Failure.sourceChanged(let old) {
            restoreRasters(for: old, frame: frame, library: library)
            restorePatches(for: old, frame: frame, library: library)
            throw Failure.sourceChanged(old)
        }
        if let recipe {
            restoreRasters(for: recipe, frame: frame, library: library)
            restorePatches(for: recipe, frame: frame, library: library)
        }
        if let recipe, recipe.raw.sha256 == verified.sha256, recipe.editLineage != nil {
            if try readFile(RecipeStore.besideRaw(frame.url)) != recipe {
                try persist(recipe, for: frame, library: library)
            } else {
                _ = publishPacks(recipe, for: frame, library: library)
            }
        }
        return recipe
    }

    private func readFile(_ url: URL) throws -> Recipe? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Recipe.decodeStrict(Data(contentsOf: url))
    }

    private func isRecord(_ recipe: Recipe, of frame: Frame) -> Bool {
        guard recipe.raw.fileName != frame.url.lastPathComponent, let sha = recipe.raw.sha256 else { return true }
        let named = frame.url.deletingLastPathComponent().appendingPathComponent(recipe.raw.fileName)
        guard let other = SourceStamp.of(named), let own = SourceStamp.of(frame.url),
              other.device != own.device || other.inode != own.inode else { return true }
        return (try? digests.digest(of: named).sha256).map { $0 != sha } ?? false
    }

    private func record(_ url: URL, of frame: Frame) throws -> Recipe? {
        guard let record = try readFile(url), isRecord(record, of: frame) else { return nil }
        return record
    }

    private static func twinSuffix(of frame: Frame) -> String {
        "-" + SHA256.hash(data: Data(frame.url.lastPathComponent.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    private static func twinLineage(_ lineage: String, of frame: Frame) -> String { lineage + twinSuffix(of: frame) }

    public static func rollLineage(_ lineage: String, of frame: Frame) -> String {
        let suffix = twinSuffix(of: frame)
        var lineage = lineage
        while lineage.count > suffix.count, lineage.hasSuffix(suffix) { lineage.removeLast(suffix.count) }
        return lineage
    }

    private static func sameLine(_ a: String?, _ b: String?, of frame: Frame) -> Bool {
        a.map { rollLineage($0, of: frame) } == b.map { rollLineage($0, of: frame) }
    }

    private func ownLineage(_ lineage: String, of frame: Frame, sha256: String, library: URL) throws -> String {
        guard let kept = try readFile(Self.journalURL(sha256: sha256, lineage: lineage, library: library)),
              !isRecord(kept, of: frame) else { return lineage }
        return Self.twinLineage(lineage, of: frame)
    }

    private func read(_ frame: Frame, verified: SourceDigests.Verified, library: URL,
                      allowReplacement: Bool = false, continuing: String? = nil) throws -> Recipe? {
        let sidecar = try readFile(RecipeStore.besideRaw(frame.url)).flatMap { isRecord($0, of: frame) ? $0 : nil }
        let legacy = sidecar == nil ? try readFile(RecipeStore.inLibrary(frame, byteCount: Int(verified.source.size), library: library)) : nil
        let published = sidecar ?? legacy
        let bindingFile = bindingURL(frame, library)
        let binding: Binding?
        if FileManager.default.fileExists(atPath: bindingFile.path) {
            binding = try JSONDecoder().decode(Binding.self, from: Data(contentsOf: bindingFile))
        } else { binding = nil }
        var protected: Recipe?
        if let binding, binding.sha256 == verified.sha256 {
            try validateLineage(binding.lineage)
            protected = try record(Self.journalURL(sha256: verified.sha256, lineage: binding.lineage, library: library), of: frame)
        }
        if protected == nil, let lineage = published?.editLineage, published?.raw.sha256 == verified.sha256 {
            try validateLineage(lineage)
            protected = try record(Self.journalURL(sha256: verified.sha256, lineage: lineage, library: library), of: frame)
        }
        if protected == nil {
            var lineages = continuing.map { [$0] } ?? []
            if continuing == nil, let published, let sha = published.raw.sha256, sha != verified.sha256,
               let lineage = published.editLineage { lineages = [lineage] }
            let directory = library.appendingPathComponent("ManualDevelopment/v2", isDirectory: true)
                .appendingPathComponent(verified.sha256, isDirectory: true)
            if FileManager.default.fileExists(atPath: directory.path) {
                let records = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                    .filter { $0.pathExtension == "json" }
                    .compactMap { try record($0, of: frame) }
                if records.count > 1 { throw Failure.conflict("more than one lineage belongs to this RAW") }
                protected = records.first.flatMap { kept in
                    lineages.isEmpty || lineages.contains { Self.sameLine($0, kept.editLineage, of: frame) } ? kept : nil
                }
            }
        }
        if let protected, protected.raw.sha256 != verified.sha256 { throw Failure.conflict("working record has another RAW identity") }
        if let published, let manual = published.manual, manual.baseline.sourceSHA256 != verified.sha256 {
            if protected == nil && !allowReplacement { throw Failure.sourceChanged(published) }
        }
        var chosen = protected
        if let published, published.raw.sha256 == verified.sha256 {
            if let local = protected, published.version >= 2 {
                if let externalLineage = published.editLineage, externalLineage != local.editLineage {
                    throw Failure.conflict("the sidecar and working record have different lineages")
                }
                let localRevision = local.editRevision ?? 0, publishedRevision = published.editRevision ?? 0
                if localRevision == publishedRevision && !sameIntent(local, published) {
                    throw Failure.conflict("the same revision contains different settings")
                }
                chosen = publishedRevision > localRevision ? mergingHistory(published, local) : mergingHistory(local, published)
            } else if let local = protected {
                chosen = mergingHistory(local, published)
            } else { chosen = published }
        }
        if chosen == nil, let published {
            switch RecipeStore.match(published.raw, to: frame.url, byteCount: Int(verified.source.size), digests: digests) {
            case .same: chosen = published
            case .different: chosen = published.forgettingSource()
            case .unknown: chosen = published.forgettingMeasurement()
            }
        }
        if let waiting = pending[key(frame, library)], waiting.recipe.raw.sha256 == verified.sha256 {
            if let current = chosen {
                if let a = current.editLineage, let b = waiting.recipe.editLineage, a != b {
                    throw Failure.conflict("pending and saved edits have different lineages")
                }
                let savedRevision = current.editRevision ?? 0, waitingRevision = waiting.recipe.editRevision ?? 0
                if waitingRevision > savedRevision {
                    chosen = mergingHistory(waiting.recipe, current)
                } else {
                    if waitingRevision == savedRevision && !sameIntent(current, waiting.recipe) {
                        throw Failure.conflict("a pending revision contains different settings")
                    }
                    chosen = mergingHistory(current, waiting.recipe)
                }
            } else { chosen = waiting.recipe }
        }
        return chosen
    }

    private func sameIntent(_ a: Recipe, _ b: Recipe) -> Bool {
        a.stock == b.stock && a.roll == b.roll && a.frame == b.frame && a.rollStock == b.rollStock && a.manual == b.manual
            && a.heldManual == b.heldManual && a.render == b.render
    }

    private func mergingHistory(_ current: Recipe, _ other: Recipe) -> Recipe {
        var merged = current
        merged.develops = Self.mergedDevelops(current.develops, other.develops)
        merged.version = max(2, merged.version, merged.requiredVersion)
        return merged
    }

    static func mergedDevelops(_ current: [Recipe.Develop], _ other: [Recipe.Develop]) -> [Recipe.Develop] {
        var history = current
        for receipt in other where !history.contains(where: { Recipe.sameDevelopReceipt($0, receipt) }) {
            history.append(receipt)
        }
        history.sort { $0.date < $1.date }
        return Array(history.suffix(Recipe.keptDevelops))
    }

    @discardableResult
    public func commit(recipe: Recipe, for frame: Frame, library: URL? = nil, replacing released: String? = nil,
                       minimumRevision: UInt64 = 0) throws -> Recipe {
        let library = library ?? RecipeStore.defaultLibrary
        try recipe.validate()
        try requireRasters(recipe, frame: frame, library: library)
        try requirePatches(recipe, frame: frame, library: library)
        let verified = try digests.digest(of: frame.url)
        if let sha = recipe.raw.sha256, sha != verified.sha256 { throw Failure.sourceIdentity }
        if let manual = recipe.manual, manual.baseline.sourceSHA256 != verified.sha256 { throw Failure.sourceIdentity }
        let canReplace = recipe.manual?.baseline.sourceSHA256 == verified.sha256
            || recipe.heldManual.map { $0.baseline.sourceSHA256 != verified.sha256 } == true || released == verified.sha256
        let previous = try read(frame, verified: verified, library: library, allowReplacement: canReplace,
                                continuing: recipe.editLineage)
        var saved = recipe
        saved.version = max(2, saved.version, saved.requiredVersion)
        saved.raw.sha256 = verified.sha256
        saved.raw.byteCount = Int(verified.source.size)
        let lineage = saved.editLineage ?? previous?.editLineage ?? UUID().uuidString.lowercased()
        try validateLineage(lineage)
        saved.editLineage = lineage
        if let previous, let kept = previous.editLineage, !Self.sameLine(kept, lineage, of: frame),
           previous.raw.sha256 == verified.sha256 { throw Failure.conflict("a new commit has another lineage") }
        if let previous, (previous.editRevision ?? 0) > (saved.editRevision ?? 0), saved.editRevision != nil {
            saved = mergingHistory(previous, saved)
        } else {
            if saved.editRevision == nil { saved.editRevision = max(previous?.editRevision ?? 0, minimumRevision) + 1 }
            if let previous, saved.editRevision == previous.editRevision, !sameIntent(saved, previous) {
                throw Failure.conflict("a committed revision was reused for different settings")
            }
            saved = previous.map { mergingHistory(saved, $0) } ?? saved
            if previous?.editRevision != saved.editRevision { saved.editDate = Date() }
            else { saved.editDate = saved.editDate ?? Date() }
        }
        try validateLineage(saved.editLineage!)
        saved.editLineage = try ownLineage(saved.editLineage!, of: frame, sha256: verified.sha256, library: library)
        let id = key(frame, library)
        pending[id] = Pending(recipe: saved, frame: frame, library: library)
        do {
            try persist(saved, for: frame, library: library)
            pending.removeValue(forKey: id)
            return saved
        } catch { throw error }
    }

    @discardableResult
    public func mergeExport(recipe snapshot: Recipe, for frame: Frame,
                            library: URL? = nil) throws -> Recipe {
        let library = library ?? RecipeStore.defaultLibrary
        try snapshot.validate()
        let verified = try digests.digest(of: frame.url)
        guard snapshot.raw.sha256 == verified.sha256 else { throw Failure.sourceIdentity }
        let latest = try read(frame, verified: verified, library: library, continuing: snapshot.editLineage)
        var current: Recipe
        if let latest, latest.raw.sha256 == verified.sha256 {
            if let a = latest.editLineage, let b = snapshot.editLineage, !Self.sameLine(a, b, of: frame) {
                throw Failure.conflict("export and current edits have different lineages")
            }
            current = (latest.editRevision ?? 0) >= (snapshot.editRevision ?? 0)
                ? mergingHistory(latest, snapshot) : mergingHistory(snapshot, latest)
        } else { current = snapshot }
        current.version = max(2, current.version, current.requiredVersion)
        current.editLineage = current.editLineage ?? UUID().uuidString.lowercased()
        current.editRevision = current.editRevision ?? 1
        current.editDate = current.editDate ?? Date()
        try validateLineage(current.editLineage!)
        current.editLineage = try ownLineage(current.editLineage!, of: frame, sha256: verified.sha256, library: library)
        try requireRasters(current, frame: frame, library: library)
        try requirePatches(current, frame: frame, library: library)
        let id = key(frame, library)
        pending[id] = Pending(recipe: current, frame: frame, library: library, isReceipt: true)
        try persist(current, for: frame, library: library)
        pending.removeValue(forKey: id)
        return current
    }

    @discardableResult
    public func flush(library: URL? = nil) throws -> [URL: Recipe] {
        let library = (library ?? RecipeStore.defaultLibrary).canonicalPath
        let writes = pending.filter { $0.value.library.canonicalPath == library }
        var persisted: [URL: Recipe] = [:]
        for (id, write) in writes {
            guard !SourceStamp.isMissing(write.frame.url) else { continue }
            let verified: SourceDigests.Verified
            do {
                verified = try digests.digest(of: write.frame.url)
            } catch where SourceStamp.isMissing(write.frame.url) {
                continue
            }
            guard verified.sha256 == write.recipe.raw.sha256 else {
                if write.isReceipt { pending.removeValue(forKey: id); continue }
                throw Failure.sourceIdentity
            }
            try persist(write.recipe, for: write.frame, library: write.library)
            pending.removeValue(forKey: id)
            persisted[write.frame.url] = write.recipe
        }
        return persisted
    }

    public func hasUnsavedAdjustments(library: URL) -> Bool {
        let path = library.canonicalPath
        for write in pending.values where !write.isReceipt && write.library.canonicalPath == path {
            let recipe = write.recipe
            guard let sha = recipe.raw.sha256, let lineage = recipe.editLineage else { return true }
            let journal = Self.journalURL(sha256: sha, lineage: lineage, library: write.library)
            let saved = (try? readFile(journal)) ?? (try? readFile(RecipeStore.besideRaw(write.frame.url)))
            guard let saved, saved.raw.sha256 == sha, saved.editLineage == nil || saved.editLineage == lineage else { return true }
            if saved.manual != recipe.manual || saved.heldManual != recipe.heldManual || saved.frame != recipe.frame
                || saved.roll != recipe.roll || saved.stock.id != recipe.stock.id
                || (saved.rollStock ?? saved.stock.id) != (recipe.rollStock ?? recipe.stock.id) {
                return true
            }
        }
        return false
    }

    public func discardPending(for frames: [Frame], library: URL? = nil) {
        let library = library ?? RecipeStore.defaultLibrary
        for frame in frames { pending.removeValue(forKey: key(frame, library)) }
    }

    private func validateLineage(_ lineage: String) throws {
        guard !lineage.isEmpty, lineage.count <= 128,
              lineage.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else {
            throw Failure.unsafeLineage
        }
    }

    private func archive(_ bytes: Data, preferred: URL, sha256: String, lineage: String, library: URL) throws {
        if FileManager.default.fileExists(atPath: preferred.path) { return }
        do { try bytes.write(to: preferred, options: .atomic) }
        catch {
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            let directory = library.appendingPathComponent("ManualDevelopment/v2/Backups", isDirectory: true)
                .appendingPathComponent(sha256, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent("\(lineage)-\(digest)").appendingPathExtension("json")
            if !FileManager.default.fileExists(atPath: file.path) { try bytes.write(to: file, options: .atomic) }
        }
    }

    private func persist(_ recipe: Recipe, for frame: Frame, library: URL) throws {
        guard let sha = recipe.raw.sha256, let lineage = recipe.editLineage else { throw Failure.sourceIdentity }
        let data = try recipe.encoded()
        let journal = Self.journalURL(sha256: sha, lineage: lineage, library: library)
        try FileManager.default.createDirectory(at: journal.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: journal, options: .atomic)
        let binding = bindingURL(frame, library)
        try FileManager.default.createDirectory(at: binding.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(Binding(sha256: sha, lineage: lineage)).write(to: binding, options: .atomic)
        let sidecar = RecipeStore.besideRaw(frame.url)
        if let old = try readFile(sidecar), old.version == 1 {
            let backup = sidecar.appendingPathExtension("v1-backup")
            try archive(Data(contentsOf: sidecar), preferred: backup, sha256: sha, lineage: lineage, library: library)
        } else if let old = try readFile(sidecar), old.manual != nil, old.raw.sha256 != sha {
            let backup = sidecar.appendingPathExtension("source-\(old.raw.sha256 ?? "unknown")-backup")
            try archive(Data(contentsOf: sidecar), preferred: backup, sha256: sha, lineage: lineage, library: library)
        }
        guard publishPacks(recipe, for: frame, library: library),
              !MaskWriteFaults.shared.isSet(.sidecarBesideRaw, library: library) else { return }
        guard (try? data.write(to: sidecar, options: .atomic)) != nil else { return }
        let pack = RecipeStore.masksBesideRaw(frame.url)
        if Self.rasterRefs(of: recipe).isEmpty, FileManager.default.fileExists(atPath: pack.path) {
            try? FileManager.default.removeItem(at: pack)
        }
        let patches = RecipeStore.patchesBesideRaw(frame.url)
        if Self.patchRefs(of: recipe).isEmpty, FileManager.default.fileExists(atPath: patches.path) {
            try? FileManager.default.removeItem(at: patches)
        }
    }
}

import ArgentCore
import Foundation

/// The stocks the app offers, with Portra 400 as the default and the first nine in number-key
/// order. Recipes and caches refer to stocks by id.
public enum StockLibrary {
    public static let order = [
        "argent-neutral",
        "kodak-portra-160", "kodak-portra-160-natural", "kodak-portra-400", "kodak-portra-800",
        "kodak-ektar-100", "kodak-gold-200", "kodak-colorplus-200", "kodak-ultramax-400",
        "fujifilm-pro-400h", "fujifilm-c200", "fujifilm-superia-400",
        "kodak-vision3-500t", "kodak-vision3-500t-cinema", "cinestill-800t",
    ]

    public struct LoadResult: Sendable {
        public let stocks: [Stock]
        /// Folders that are not loadable stocks, with the reason, for a log line.
        public let failures: [(folder: String, reason: String)]
    }

    /// Every stock folder under `directory` (bundled) plus optional user stocks under `userDirectory`.
    /// Bundled stocks appear first in library order (then any extra bundled test stocks by id),
    /// followed by user stocks sorted alphabetically by display name.
    public static func load(from directory: URL, userDirectory: URL? = nil, includeMonochrome: Bool = false) -> LoadResult {
        let folders = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey],
                                                                    options: [.skipsHiddenFiles])) ?? []
        let candidates = folders.filter { folder in
            !StockArchive.folderNames.contains(folder.lastPathComponent)
                && (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
        var bundled: [Stock] = includeMonochrome ? MonochromeFilm.stocks : []
        var failures: [(String, String)] = []
        if !candidates.isEmpty {
            let loaded = Slots<Result<Stock, Error>?>(Array(repeating: nil, count: candidates.count))
            DispatchQueue.concurrentPerform(iterations: candidates.count) { index in
                loaded.set(index, Result { try Stock.load(from: candidates[index], origin: .bundled) })
            }
            for (index, outcome) in loaded.all.enumerated() {
                guard let outcome else { continue }
                switch outcome {
                case .success(let stock):
                    if !bundled.contains(where: { $0.id == stock.id && $0.monochrome != nil }) { bundled.append(stock) }
                case .failure(let error):
                    failures.append((candidates[index].lastPathComponent, "\(error)"))
                }
            }
        }
        let ordered = includeMonochrome ? order + MonochromeFilm.stocks.map(\.id) : order
        // The first place an id has, as `firstIndex(of:)` gave it.
        let rankByID = Dictionary(ordered.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
        let fallbackRank = ordered.count
        bundled.sort { (rankByID[$0.id] ?? fallbackRank, $0.id) < (rankByID[$1.id] ?? fallbackRank, $1.id) }

        var stocks = bundled
        if let userDirectory {
            let userResult = loadUserStocks(from: userDirectory, excluding: Set(bundled.map(\.id)))
            stocks.append(contentsOf: userResult.stocks)
            failures.append(contentsOf: userResult.failures)
        }
        return LoadResult(stocks: stocks, failures: failures.sorted { $0.0 < $1.0 })
    }

    /// Loads user stock folders from `directory`, enforcing the `user-` id prefix and rejecting any id
    /// that collides with `reservedIDs` or another folder in `directory`.
    public static func loadUserStocks(from directory: URL, excluding reservedIDs: Set<String> = []) -> LoadResult {
        let folders = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey],
                                                                    options: [.skipsHiddenFiles])) ?? []
        let sortedFolders = folders.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var seenIDs = reservedIDs
        var stocks: [Stock] = []
        var failures: [(String, String)] = []
        if !sortedFolders.isEmpty {
            let loaded = Slots<Result<Stock, Error>?>(Array(repeating: nil, count: sortedFolders.count))
            DispatchQueue.concurrentPerform(iterations: sortedFolders.count) { index in
                let folder = sortedFolders[index]
                let hasSpec = FileManager.default.fileExists(
                    atPath: folder.appendingPathComponent(Stock.specFileName).path
                )
                let origin: Stock.Origin = hasSpec ? .userBuilt : .userImported
                loaded.set(index, Result { try Stock.load(from: folder, origin: origin) })
            }
            for (index, outcome) in loaded.all.enumerated() {
                guard let outcome else { continue }
                let folder = sortedFolders[index]
                switch outcome {
                case .success(let stock):
                    guard stock.id.hasPrefix(Stock.userIDPrefix), stock.id.count > Stock.userIDPrefix.count else {
                        failures.append((folder.lastPathComponent,
                                         "user stock id '\(stock.id)' must start with '\(Stock.userIDPrefix)'"))
                        continue
                    }
                    guard seenIDs.insert(stock.id).inserted else {
                        failures.append((folder.lastPathComponent,
                                         "stock id '\(stock.id)' collides with an existing stock"))
                        continue
                    }
                    stocks.append(stock)
                case .failure(let error):
                    failures.append((folder.lastPathComponent, "\(error)"))
                }
            }
        }
        stocks.sort {
            ($0.displayName.lowercased(), $0.id) < ($1.displayName.lowercased(), $1.id)
        }
        return LoadResult(stocks: stocks, failures: failures.sorted { $0.0 < $1.0 })
    }
}

/// Released stock revisions kept by `(id, digest)`, so a recipe written against a stock since rebaked, to schema 3 or
/// otherwise, develops through the exact revision it names rather than failing or drifting to the current bake.
///
/// Each root holds `<root>/<stock id>/<digest or a prefix of it, 12 hex digits or more>/` with the revision's
/// `stock.json` and assets as released. A revision is offered for a digest only when the folder's stock, loaded, has
/// that id and that digest: the folder name only finds it.
///
/// A revision folder in the app holds its manifest, any spec, and only the assets no bundled stock holds byte for byte
/// (`scripts/build-app.sh`): each other asset its manifest declares is read from `sharedAssets` by its SHA-256 and verified
/// against it (`Stock.load(from:origin:sharedAssets:)`). A folder that holds all its own files loads from them alone.
public struct StockArchive: Sendable {
    /// The roots' conventional names beside a bundled stocks folder: `Stocks/Archive` and `Stocks/LegacyStocks`.
    public static let folderNames: Set<String> = ["Archive", "LegacyStocks"]
    /// The shortest digest prefix a revision folder may be named by.
    public static let minimumPrefix = 12

    public let roots: [URL]
    /// The bundled stock folders an archived revision may take a declared asset from.
    public let sharedAssets: [URL]

    public init(roots: [URL], sharedAssets: [URL] = []) {
        var seen = Set<String>()
        self.roots = roots.filter { seen.insert($0.standardizedFileURL.path).inserted }
        var seenShared = Set<String>()
        self.sharedAssets = sharedAssets.filter { seenShared.insert($0.standardizedFileURL.path).inserted }
    }

    /// The archive kept beside a bundled stocks folder, sharing the files of the stock folders in it.
    public static func beside(_ stocksDirectory: URL) -> StockArchive {
        let folders = (try? FileManager.default.contentsOfDirectory(at: stocksDirectory, includingPropertiesForKeys: [.isDirectoryKey],
                                                                    options: [.skipsHiddenFiles])) ?? []
        let stockFolders = folders.filter { folder in
            !folderNames.contains(folder.lastPathComponent) && (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
        return StockArchive(roots: Self.roots(beside: stocksDirectory),
                            sharedAssets: stockFolders.sorted { $0.lastPathComponent < $1.lastPathComponent })
    }

    /// The archive beside the folder each bundled stock in `stocks` was loaded from, sharing those stocks' files.
    public static func inferred(from stocks: [Stock]) -> StockArchive {
        let folders = stocks.filter { $0.origin == .bundled }.compactMap(\.sourceDirectory)
        var seen = Set<String>()
        let parents = folders.map { $0.deletingLastPathComponent() }.filter { seen.insert($0.standardizedFileURL.path).inserted }
        return StockArchive(roots: parents.flatMap(Self.roots(beside:)), sharedAssets: folders)
    }

    private static func roots(beside stocksDirectory: URL) -> [URL] {
        folderNames.sorted().map { stocksDirectory.appendingPathComponent($0, isDirectory: true) }
    }

    /// The archived revision of `id` whose `digest` is `digest`, or `nil` when no root holds it.
    public func revision(id: String, digest: String) -> Stock? {
        guard Self.isPlainComponent(id), digest.count >= Self.minimumPrefix, digest.allSatisfy(\.isHexDigit) else { return nil }
        let fm = FileManager.default
        for root in roots {
            let stockFolder = root.appendingPathComponent(id, isDirectory: true)
            let names = (try? fm.contentsOfDirectory(atPath: stockFolder.path)) ?? []
            let candidates = names.filter { name in
                name.count >= Self.minimumPrefix && Self.isPlainComponent(name)
                    && digest.lowercased().hasPrefix(name.lowercased())
            }.sorted { $0.count > $1.count }
            for name in candidates {
                guard let stock = try? Stock.load(from: stockFolder.appendingPathComponent(name, isDirectory: true), origin: .bundled,
                                                  sharedAssets: sharedAssets),
                      stock.id == id, stock.digest == digest else { continue }
                return stock
            }
        }
        return nil
    }

    /// Copies the stock folder at `source` into `root` as the revision its stock is, exactly as released: its manifest,
    /// every file the manifest names that is there, and its spec. Returns the revision's folder.
    @discardableResult
    public static func archive(stockAt source: URL, into root: URL) throws -> URL {
        let stock = try Stock.load(from: source, origin: .bundled)
        guard isPlainComponent(stock.id) else { throw StockError.badValue("stock id \(stock.id) is not a plain folder name") }
        let fm = FileManager.default
        let folder = root.appendingPathComponent(stock.id, isDirectory: true)
            .appendingPathComponent(stock.digest, isDirectory: true)
        if fm.fileExists(atPath: folder.path) {
            guard (try? Stock.load(from: folder, origin: .bundled))?.digest == stock.digest else {
                throw StockError.badValue("\(folder.path) holds another revision")
            }
            return folder
        }
        let staging = root.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            for name in [Stock.manifestName, Stock.specFileName] + stock.declaredAssetFiles
            where fm.fileExists(atPath: source.appendingPathComponent(name).path) {
                try fm.copyItem(at: source.appendingPathComponent(name), to: staging.appendingPathComponent(name))
            }
            guard try Stock.load(from: staging, origin: .bundled).digest == stock.digest else {
                throw StockError.badValue("the archived copy of \(stock.id) does not reproduce its digest")
            }
            try fm.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: staging, to: folder)
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
        return folder
    }

    private static func isPlainComponent(_ name: String) -> Bool {
        Stock.isPlainFileName(name) && !name.hasPrefix(".")
    }
}

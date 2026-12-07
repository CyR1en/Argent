import ArgentCore
import Foundation

extension UserStockStore {
    public enum ArchiveError: LocalizedError {
        case invalidPackage
        case tooLarge
        case zipFailed
        /// A schema 3 package holds a file its manifest does not declare.
        case undeclaredFile(String)
        /// A declared asset is missing or is not the bytes its SHA-256 declares.
        case corruptAsset(String)
        /// The stock as installed or packed does not reproduce the look of the stock it came from.
        case digestMismatch

        public var errorDescription: String? {
            switch self {
            case .invalidPackage: "The package must contain one stock.json and its stock files in a single folder."
            case .tooLarge: "The stock package is too large."
            case .zipFailed: "The stock ZIP could not be read or written."
            case .undeclaredFile(let name): "The stock package holds \(name), which its manifest does not declare."
            case .corruptAsset(let name): "The stock package's \(name) is missing or does not match its declared SHA-256."
            case .digestMismatch: "The stock package does not reproduce the stock's look."
            }
        }
    }

    /// A ZIP with a stock at its root (or in one enclosing folder), or an unpacked stock folder.
    ///
    /// A schema 1 or 2 stock is installed as `Stock.write` writes it. A schema 3 stock is installed byte for byte: every
    /// asset its manifest declares, each checked against the SHA-256 in `assets`, and nothing it does not declare. Its
    /// manifest changes only in its `id` when that is taken, and the installed stock must reproduce the package's digest.
    public func importStock(from source: URL, excluding reservedIDs: Set<String> = []) throws -> Stock {
        try Self.withStaging { staging in
            let contents = staging.appendingPathComponent("stock", isDirectory: true)
            let fm = FileManager.default
            try fm.createDirectory(at: contents, withIntermediateDirectories: false)
            let resource = try source.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey])
            let extras: [String]
            if resource.isDirectory == true {
                extras = try Self.stageFolder(source, in: contents)
            } else {
                guard resource.isRegularFile == true else { throw ArchiveError.invalidPackage }
                guard let size = resource.fileSize, size <= Self.packageLimit else { throw ArchiveError.tooLarge }
                let zip = staging.appendingPathComponent("stock.zip")
                try fm.copyItem(at: source, to: zip)
                extras = try Self.unpack(zip, into: contents)
            }

            let specURL = contents.appendingPathComponent(Stock.specFileName)
            let spec = fm.fileExists(atPath: specURL.path) ? try Data(contentsOf: specURL) : nil
            let loaded = try Stock.load(from: contents, origin: spec == nil ? .userImported : .userBuilt)
            guard RollControls.RatedAt.allCases.allSatisfy({ rating in
                let iso = (loaded.boxSpeed * exp2(-Float(rating.stops))).rounded()
                return Int(exactly: iso).map { $0 > 0 } == true
            }) else { throw StockError.badValue("boxSpeed is outside the supported range for Rated At") }
            let directories = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
            let usedIDs = Set((directories + Array(reservedIDs) + loadAll().stocks.map(\.id)).map { $0.lowercased() })
            let id = Self.isValidUserStockID(loaded.id) && loaded.id.utf8.count <= 240 && !usedIDs.contains(loaded.id.lowercased())
                ? loaded.id : Self.makeID(from: String(loaded.displayName.prefix(100)), existingIDs: usedIDs)

            if loaded.manifestSchema >= 3 {
                let files = try Self.verifyPackage(contents, stock: loaded, extras: extras)
                var manifest = try Data(contentsOf: contents.appendingPathComponent(Stock.manifestName))
                if id != loaded.id { manifest = try Self.manifest(manifest, renamedTo: id) }
                let installed = try installExactly(from: contents, id: id, files: files, manifest: manifest, specData: spec)
                let stock: Stock
                do {
                    stock = try Stock.load(from: installed, origin: loaded.origin)
                    guard stock.digest == loaded.digest else { throw ArchiveError.digestMismatch }
                } catch {
                    try? fm.removeItem(at: installed)
                    throw error
                }
                return stock
            }

            let stock = Stock(id: id, displayName: loaded.displayName, modelledFilm: loaded.modelledFilm,
                              status: loaded.status, boxSpeed: loaded.boxSpeed, densityRange: loaded.densityRange,
                              exposurePerUnit: loaded.exposurePerUnit, negative: loaded.negative, print: loaded.print,
                              grain: loaded.grain, halation: loaded.halation, modelledPrint: loaded.modelledPrint,
                              origin: loaded.origin, canisterColor: loaded.canisterColor, characterLine: loaded.characterLine,
                              hasSpec: loaded.hasSpec, monochromeGrain: loaded.monochromeGrain,
                              scenePresence: loaded.scenePresence, scenePresenceReference: loaded.scenePresenceReference,
                              captureIlluminantKelvin: loaded.captureIlluminantKelvin)
            let installed = try install(stock, specData: spec)
            return try Stock.load(from: installed, origin: stock.origin)
        }
    }

    /// Exports a portable ZIP of the stock's folder as it is: its manifest, every file the manifest names that is there,
    /// and any builder spec. The package must load to the stock's own digest.
    public func exportStock(id: String, to destination: URL) throws {
        let source = try stockDirectory(for: id)
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else { throw UserStockStoreError.notFound(id) }
        let stock = try Stock.load(from: source)
        let spec = specData(for: id)
        try Self.withStaging { staging in
            let contents = staging.appendingPathComponent("stock", isDirectory: true)
            try fm.createDirectory(at: contents, withIntermediateDirectories: false)
            var entries = [Stock.manifestName]
            try fm.copyItem(at: source.appendingPathComponent(Stock.manifestName),
                            to: contents.appendingPathComponent(Stock.manifestName))
            for name in stock.declaredAssetFiles where fm.fileExists(atPath: source.appendingPathComponent(name).path) {
                guard Self.isSafeEntryName(name), stock.manifestSchema >= 3 || Self.isStockFile(name) else {
                    throw ArchiveError.invalidPackage
                }
                try fm.copyItem(at: source.appendingPathComponent(name), to: contents.appendingPathComponent(name))
                entries.append(name)
            }
            if let spec {
                try spec.write(to: contents.appendingPathComponent(Stock.specFileName))
                entries.append(Stock.specFileName)
            }
            guard try Stock.load(from: contents).digest == stock.digest else { throw ArchiveError.digestMismatch }
            let zip = staging.appendingPathComponent("stock.zip")
            _ = try Self.runZipTool("zip", ["-q", "-X", zip.path] + entries, workingDirectory: contents, limit: 4096)
            try Data(contentsOf: zip).write(to: destination, options: .atomic)
        }
    }

    private static let packageLimit = 256 << 20
    private static let fileLimit = 128 << 20

    private static func isStockFile(_ name: String) -> Bool {
        name == Stock.manifestName || name == Stock.specFileName
            || name.lowercased().hasSuffix(".lut3d") || name.lowercased().hasSuffix(".cube")
    }

    /// Declared Schema 3 asset filenames read from a manifest before staging, so any declared asset passes staging
    /// while preserving safe-filename and size validation.
    private static func declaredSchema3Files(from manifestData: Data) -> Set<String> {
        guard let object = try? JSONSerialization.jsonObject(with: manifestData) as? [String: Any],
              (object["schema"] as? Int) == 3 else { return [] }
        var names = Set<String>()
        func add(_ value: Any?) {
            guard let name = value as? String, isSafeEntryName(name), name != Stock.manifestName, name != Stock.specFileName else {
                return
            }
            names.insert(name)
        }
        if let assets = object["assets"] as? [String: Any] {
            for key in assets.keys { add(key) }
        }
        for key in ["negative", "print"] {
            if let section = object[key] as? [String: Any] {
                add(section["file"])
                add(section["binary"])
            }
        }
        if let processes = object["processVariants"] as? [[String: Any]] {
            for entry in processes {
                for key in ["negative", "print"] {
                    if let section = entry[key] as? [String: Any] {
                        add(section["file"])
                        add(section["binary"])
                    }
                }
            }
        }
        if let prints = object["printVariants"] as? [[String: Any]] {
            for entry in prints {
                add(entry["file"])
                add(entry["binary"])
            }
        }
        return names
    }

    /// A name `zip` and `unzip` take literally: no option prefix, no wildcard, no control character, no path.
    private static func isSafeEntryName(_ name: String) -> Bool {
        Stock.isPlainFileName(name) && !name.hasPrefix("-")
            && name.rangeOfCharacter(from: CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "*?[]\\"))) == nil
    }

    /// Hidden files and the Finder's resource forks travel with any folder or ZIP and declare nothing.
    private static func isIncidental(_ path: String) -> Bool {
        path.hasPrefix("__MACOSX/") || path.split(separator: "/").last.map { $0.hasPrefix(".") } == true
    }

    /// A schema 3 package's files, checked: nothing beside the manifest and spec that the manifest does not declare,
    /// and every declared asset there with the SHA-256 it declares. Returns the declared files it holds.
    private static func verifyPackage(_ contents: URL, stock: Stock, extras: [String]) throws -> [String] {
        if let extra = extras.first { throw ArchiveError.undeclaredFile(extra) }
        let fm = FileManager.default
        let declared = Set(stock.declaredAssetFiles)
        let present = try fm.contentsOfDirectory(atPath: contents.path).filter { declared.contains($0) || !isIncidental($0) }
        for name in present where name != Stock.manifestName && name != Stock.specFileName && !declared.contains(name) {
            throw ArchiveError.undeclaredFile(name)
        }
        for (name, digest) in stock.assetDigests {
            let url = contents.appendingPathComponent(name)
            guard fm.fileExists(atPath: url.path), let data = try? Data(contentsOf: url), Stock.sha256Hex(data) == digest else {
                throw ArchiveError.corruptAsset(name)
            }
        }
        return present.filter(declared.contains).sorted()
    }

    /// The manifest `data` with its top-level `id` replaced, everything else as JSON reads it.
    private static func manifest(_ data: Data, renamedTo id: String) throws -> Data {
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ArchiveError.invalidPackage
        }
        object["id"] = id
        return try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys,
                                                                             .withoutEscapingSlashes])
    }

    private static func withStaging<T>(_ action: (URL) throws -> T) throws -> T {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("argent-stock-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        return try action(staging)
    }

    /// Copies `folder`'s stock files into `contents`; returns the names of anything else in it, which a schema 3 stock
    /// must not hold.
    private static func stageFolder(_ folder: URL, in contents: URL) throws -> [String] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))
        var declared = Set<String>()
        if let manifestFile = files.first(where: { $0.lastPathComponent == Stock.manifestName }) {
            let resource = try manifestFile.resourceValues(forKeys: keys)
            guard resource.isRegularFile == true, resource.isSymbolicLink != true else { throw ArchiveError.invalidPackage }
            guard let size = resource.fileSize, size <= fileLimit else { throw ArchiveError.tooLarge }
            declared = declaredSchema3Files(from: try Data(contentsOf: manifestFile))
        }
        var remaining = packageLimit
        var extras: [String] = []
        for file in files {
            let name = file.lastPathComponent
            guard isStockFile(name) || declared.contains(name) else {
                if !isIncidental(name) { extras.append(name) }
                continue
            }
            let resource = try file.resourceValues(forKeys: keys)
            guard resource.isRegularFile == true, resource.isSymbolicLink != true else { throw ArchiveError.invalidPackage }
            guard let size = resource.fileSize, size <= min(fileLimit, remaining) else { throw ArchiveError.tooLarge }
            remaining -= size
            try FileManager.default.copyItem(at: file, to: contents.appendingPathComponent(name))
        }
        return extras.sorted()
    }

    /// Streams the package's stock files into `contents`; returns the entries it left out, which a schema 3 stock must
    /// not hold.
    private static func unpack(_ zip: URL, into contents: URL) throws -> [String] {
        let listing = try runZipTool("unzip", ["-Z1", zip.path], limit: 64 << 10)
        guard let text = String(data: listing, encoding: .utf8) else { throw ArchiveError.invalidPackage }
        let entries = text.split(separator: "\n").map(String.init).filter {
            !$0.hasPrefix("__MACOSX/") && !$0.hasSuffix("/")
        }
        let manifests = entries.filter { $0.split(separator: "/").last == Substring(Stock.manifestName) }
        guard manifests.count == 1, let manifest = manifests.first else { throw ArchiveError.invalidPackage }
        let prefix = String(manifest.dropLast(Stock.manifestName.count))
        guard prefix.isEmpty || prefix.dropLast().contains("/") == false else { throw ArchiveError.invalidPackage }
        guard manifest.split(separator: "/").allSatisfy({ part in
            !part.hasPrefix("-") && part != "." && part != ".."
                && part.rangeOfCharacter(from: CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "*?[]\\"))) == nil
        }), !manifest.hasPrefix("/") else { throw ArchiveError.invalidPackage }

        // Read the manifest first so Schema 3 packages can stage any declared safe asset filename.
        let manifestData = try runZipTool("unzip", ["-p", zip.path, manifest], limit: min(fileLimit, packageLimit))
        let declared = declaredSchema3Files(from: manifestData)

        // Stream named members only; the ZIP never controls a filesystem extraction path.
        var names = Set<String>()
        var remaining = packageLimit
        var extras: [String] = []
        for path in entries {
            guard path.hasPrefix(prefix) else {
                if !isIncidental(path) { extras.append(path) }
                continue
            }
            let name = String(path.dropFirst(prefix.count))
            guard !name.contains("/"), isStockFile(name) || declared.contains(name) else {
                if !isIncidental(path) { extras.append(path) }
                continue
            }
            guard names.insert(name.lowercased()).inserted, path.split(separator: "/").allSatisfy({ part in
                !part.hasPrefix("-") && part != "." && part != ".."
                    && part.rangeOfCharacter(from: CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "*?[]\\"))) == nil
            }), !path.hasPrefix("/") else { throw ArchiveError.invalidPackage }
            let data: Data
            if path == manifest {
                guard manifestData.count <= min(fileLimit, remaining) else { throw ArchiveError.tooLarge }
                data = manifestData
            } else {
                data = try runZipTool("unzip", ["-p", zip.path, path], limit: min(fileLimit, remaining))
            }
            remaining -= data.count
            try data.write(to: contents.appendingPathComponent(name))
        }
        return extras.sorted()
    }

    private static func runZipTool(_ tool: String, _ arguments: [String], workingDirectory: URL? = nil,
                                   limit: Int) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/\(tool)")
        process.arguments = arguments
        process.currentDirectoryURL = workingDirectory
        process.environment = ProcessInfo.processInfo.environment.filter {
            !["ZIP", "ZIPOPT", "UNZIP", "UNZIPOPT", "ZIPINFO", "ZIPINFOOPT"].contains($0.key)
        }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let output = pipe.fileHandleForReading
        var data = Data()
        do {
            while let chunk = try output.read(upToCount: 64 << 10), !chunk.isEmpty {
                guard chunk.count <= limit - data.count else { throw ArchiveError.tooLarge }
                data.append(chunk)
            }
        } catch {
            try? output.close()
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
            throw error
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw ArchiveError.zipFailed }
        return data
    }
}

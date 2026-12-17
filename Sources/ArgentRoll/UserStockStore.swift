import ArgentCore
import Foundation

public enum UserStockStoreError: Error, LocalizedError, Equatable, Sendable {
    case invalidID(String)
    case notFound(String)

    public var errorDescription: String? {
        switch self {
        case .invalidID(let id):
            "Invalid user stock id '\(id)': must start with '\(Stock.userIDPrefix)' and contain only letters, digits, '-' or '_'."
        case .notFound(let id):
            "User stock '\(id)' does not exist."
        }
    }
}

public struct UserStockStore: Sendable {
    public let folder: URL

    public static var defaultFolder: URL {
        ApplicationSupport.folder.appendingPathComponent("Stocks", isDirectory: true)
    }

    public init(folder: URL) {
        self.folder = folder
    }

    public static func isValidUserStockID(_ id: String) -> Bool {
        guard id.hasPrefix(Stock.userIDPrefix) else { return false }
        let suffix = id.dropFirst(Stock.userIDPrefix.count)
        guard !suffix.isEmpty else { return false }
        return suffix.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_")
        }
    }

    public static func makeID(from displayName: String, existingIDs: Set<String> = []) -> String {
        var slug = ""
        var lastWasDash = false
        for scalar in displayName.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar), scalar.isASCII {
                slug.unicodeScalars.append(scalar)
                lastWasDash = false
            } else if !lastWasDash, !slug.isEmpty {
                slug.append("-")
                lastWasDash = true
            }
        }
        while slug.hasSuffix("-") { slug.removeLast() }
        let base = Stock.userIDPrefix + (slug.isEmpty ? "stock" : slug)
        if !existingIDs.contains(base) { return base }
        var n = 2
        while existingIDs.contains("\(base)-\(n)") { n += 1 }
        return "\(base)-\(n)"
    }

    public func stockDirectory(for id: String) throws -> URL {
        guard Self.isValidUserStockID(id) else { throw UserStockStoreError.invalidID(id) }
        return folder.appendingPathComponent(id, isDirectory: true)
    }

    public func loadAll(excluding reservedIDs: Set<String> = []) -> StockLibrary.LoadResult {
        StockLibrary.loadUserStocks(from: folder, excluding: reservedIDs)
    }

    @discardableResult
    public func save(_ stock: Stock, specData: Data? = nil) throws -> URL {
        try write(stock, specData: specData, replacing: true)
    }

    @discardableResult
    public func install(_ stock: Stock, specData: Data? = nil) throws -> URL {
        try write(stock, specData: specData, replacing: false)
    }

    private func write(_ stock: Stock, specData: Data?, replacing: Bool) throws -> URL {
        let target = try stockDirectory(for: stock.id)
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)

        let staging = folder.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        do {
            try stock.write(to: staging)
            if let specData {
                try specData.write(to: staging.appendingPathComponent(Stock.specFileName), options: .atomic)
            }
            if replacing, fm.fileExists(atPath: target.path) {
                _ = try fm.replaceItemAt(target, withItemAt: staging)
            } else {
                try fm.moveItem(at: staging, to: target)
            }
            return target
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    @discardableResult
    func installExactly(from source: URL, id: String, files: [String], manifest: Data, specData: Data?) throws -> URL {
        let target = try stockDirectory(for: id)
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let staging = folder.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: false)
            for name in files where name != Stock.manifestName && name != Stock.specFileName {
                guard Stock.isPlainFileName(name) else { throw StockError.badValue("\(name) is not a plain file name") }
                try fm.copyItem(at: source.appendingPathComponent(name), to: staging.appendingPathComponent(name))
            }
            try manifest.write(to: staging.appendingPathComponent(Stock.manifestName), options: .atomic)
            if let specData {
                try specData.write(to: staging.appendingPathComponent(Stock.specFileName), options: .atomic)
            }
            try fm.moveItem(at: staging, to: target)
            return target
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    public func delete(id: String) throws {
        let target = try stockDirectory(for: id)
        let fm = FileManager.default
        guard fm.fileExists(atPath: target.path) else { throw UserStockStoreError.notFound(id) }
        try fm.removeItem(at: target)
    }

    public func specData(for id: String) -> Data? {
        guard let target = try? stockDirectory(for: id) else { return nil }
        return try? Data(contentsOf: target.appendingPathComponent(Stock.specFileName))
    }
}

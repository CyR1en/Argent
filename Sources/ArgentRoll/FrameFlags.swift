import ArgentCore
import CryptoKit
import Foundation

public struct FlagRecord: Sendable, Equatable, Codable {
    public static let formatName = "camera.argent.flags"
    public static let currentVersion = 1

    public var format = FlagRecord.formatName
    public var version = FlagRecord.currentVersion
    public var frames: [Entry]

    public struct Entry: Sendable, Equatable, Codable {
        public var fileName: String
        public var byteCount: Int
        public var captureDate: Date?

        public init(fileName: String, byteCount: Int, captureDate: Date?) {
            self.fileName = fileName
            self.byteCount = byteCount
            self.captureDate = captureDate
        }

        public init(_ frame: Frame, byteCount: Int) {
            self.init(fileName: frame.url.lastPathComponent, byteCount: byteCount, captureDate: frame.info.captureDate)
        }

        var captureMilliseconds: Int64? {
            captureDate.flatMap { Int64(exactly: ($0.timeIntervalSince1970 * 1000).rounded()) }
        }

        fileprivate var hasValidCaptureDate: Bool { captureDate == nil || captureMilliseconds != nil }

        public func matches(_ other: Entry) -> Bool {
            guard fileName == other.fileName, byteCount == other.byteCount else { return false }
            if let captureMilliseconds { return captureMilliseconds == other.captureMilliseconds }
            return captureDate == nil && other.captureDate == nil
        }
    }

    public init(frames: [Entry]) {
        struct Identity: Hashable {
            let fileName: String
            let byteCount: Int
            let captureMilliseconds: Int64?
        }
        var seen: Set<Identity> = []
        var kept: [Entry] = []
        for entry in frames where entry.hasValidCaptureDate {
            let identity = Identity(fileName: entry.fileName, byteCount: entry.byteCount, captureMilliseconds: entry.captureMilliseconds)
            if seen.insert(identity).inserted { kept.append(entry) }
        }
        self.frames = kept.sorted {
            ($0.fileName, $0.captureMilliseconds ?? .min, $0.byteCount) < ($1.fileName, $1.captureMilliseconds ?? .min, $1.byteCount)
        }
    }

    public func matched(to identities: [URL: Entry]) -> (flagged: [URL: Entry], unmatched: [Entry]) {
        let byName = Dictionary(grouping: frames, by: \.fileName)
        var flagged: [URL: Entry] = [:]
        var matchedNames: [String: [Entry]] = [:]
        for (url, identity) in identities {
            guard let entry = byName[identity.fileName]?.first(where: { $0.matches(identity) }) else { continue }
            flagged[url] = entry
            matchedNames[entry.fileName, default: []].append(entry)
        }
        let unmatched = frames.filter { entry in !(matchedNames[entry.fileName] ?? []).contains(where: entry.matches) }
        return (flagged, unmatched)
    }
}

public struct FlagStore: Sendable {
    public enum Stored: Sendable, Equatable {
        case none
        case record(FlagRecord)
        case unreadable
        case future(Int)
    }

    public let library: URL

    public init(library: URL = RecipeStore.defaultLibrary) {
        self.library = library
    }

    public var folder: URL { library.appendingPathComponent("Flags/v1", isDirectory: true) }

    public func file(for roll: URL) -> URL {
        let name = SHA256.hash(data: Data(roll.canonicalPath.utf8)).map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent(name).appendingPathExtension("json")
    }

    public func stored(for roll: URL) -> Stored {
        let data: Data
        do {
            data = try Data(contentsOf: file(for: roll))
        } catch CocoaError.fileReadNoSuchFile {
            return .none
        } catch {
            return .unreadable
        }
        struct Header: Decodable { var format: String; var version: Int }
        guard let header = try? JSONDecoder().decode(Header.self, from: data), header.format == FlagRecord.formatName
        else { return .unreadable }
        guard header.version <= FlagRecord.currentVersion else { return .future(header.version) }
        guard let record = try? JSONDecoder().decode(FlagRecord.self, from: data), record.version >= 1,
              record.frames.allSatisfy(\.hasValidCaptureDate) else { return .unreadable }
        return .record(record)
    }

    public func record(for roll: URL) -> FlagRecord? {
        if case .record(let record) = stored(for: roll) { return record }
        return nil
    }

    @discardableResult
    public func save(_ record: FlagRecord, for roll: URL) throws -> Bool {
        switch stored(for: roll) {
        case .unreadable, .future: return false
        case .none, .record: break
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(record)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: file(for: roll), options: .atomic)
        return true
    }
}

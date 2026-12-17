import ArgentCore
import Foundation

public struct MergeDocument: Codable, Sendable, Equatable {
    public static let format = "camera.argent.merge", currentVersion = 1, fileExtension = MergedFrameNeedsMerge.fileExtension
    public static let memberCounts = 2...9

    public struct Member: Codable, Sendable, Equatable {
        public var fileName: String
        public var byteCount: Int64
        public var captureDate: Date?
        public var sha256: String
        public var exposureStops: Double
        public var homography: [Double]
        public var isIncluded: Bool

        public init(fileName: String, byteCount: Int64, captureDate: Date?, sha256: String, exposureStops: Double,
                    homography: [Double] = MergeDocument.identity, isIncluded: Bool = true) {
            self.fileName = fileName
            self.byteCount = byteCount
            self.captureDate = captureDate
            self.sha256 = sha256
            self.exposureStops = exposureStops
            self.homography = homography
            self.isIncluded = isIncluded
        }
    }

    public static let identity: [Double] = [1, 0, 0, 0, 1, 0, 0, 0, 1]

    public var id: UUID
    public var law: Int
    public var registration: Int
    public var base: Int
    public var members: [Member]

    public init(id: UUID = UUID(), law: Int, registration: Int, base: Int, members: [Member]) {
        self.id = id
        self.law = law
        self.registration = registration
        self.base = base
        self.members = members
    }

    public static func name(firstMember: String) -> String {
        let stem = (firstMember as NSString).pathExtension.lowercased() == "arw" ? (firstMember as NSString).deletingPathExtension : firstMember
        return stem + "-merged"
    }

    public static func url(firstMember: URL) -> URL {
        firstMember.deletingLastPathComponent().appendingPathComponent(name(firstMember: firstMember.lastPathComponent))
            .appendingPathExtension(fileExtension)
    }

    public static func isDocument(_ url: URL) -> Bool { url.pathExtension.lowercased() == fileExtension }

    public var baseMember: Member { members[base] }

    public static func baseURL(of file: URL) -> URL {
        guard isDocument(file), let document = try? read(file) else { return file }
        return document.memberURLs(beside: file)[document.base]
    }

    public func memberURLs(beside url: URL) -> [URL] {
        let folder = url.deletingLastPathComponent()
        return members.map { folder.appendingPathComponent($0.fileName, isDirectory: false) }
    }

    public enum ReadFailure: Error, LocalizedError, Equatable, Sendable {
        case wrongFormat
        case newerVersion(Int)
        case invalid(String)

        public var errorDescription: String? {
            switch self {
            case .wrongFormat: return "This file is not an Argent merge."
            case .newerVersion: return "This merge was made by a newer Argent; it has been left as it is."
            case .invalid(let reason): return "This merge could not be read: \(reason). It has been left as it is."
            }
        }
    }

    public static func read(_ url: URL) throws -> MergeDocument {
        try decode(Data(contentsOf: url))
    }

    public static func decode(_ data: Data) throws -> MergeDocument {
        struct Header: Decodable { var format: String; var version: Int }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            guard let date = (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
                    ?? (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: false))) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not an ISO 8601 date"))
            }
            return date
        }
        guard let header = try? decoder.decode(Header.self, from: data), header.format == format else { throw ReadFailure.wrongFormat }
        guard header.version <= currentVersion else { throw ReadFailure.newerVersion(header.version) }
        guard header.version >= 1 else { throw ReadFailure.invalid("version \(header.version)") }
        struct Versions: Decodable { var law: Int?; var registration: Int? }
        if let versions = try? decoder.decode(Versions.self, from: data) {
            let law = versions.law ?? 0, registration = versions.registration ?? 0
            if law > BracketMerge.lawVersion || registration > BracketRegistration.version {
                throw ReadFailure.newerVersion(max(law, registration))
            }
        }
        let document: MergeDocument
        do {
            document = try decoder.decode(MergeDocument.self, from: data)
        } catch {
            throw ReadFailure.invalid(error.localizedDescription)
        }
        try document.validate()
        return document
    }

    /// What every document must be, read or written: two to nine members, each a plain file name of a raw, none twice in any
    /// case (a Mac's volumes tell names apart without case, as a rule), a whole-file SHA-256, a size, finite numbers and a
    /// homography of nine; a base among them that is included; versions from 1.
    public func validate() throws {
        func invalid(_ reason: String) -> ReadFailure { .invalid(reason) }
        guard Self.memberCounts.contains(members.count) else {
            throw invalid("a merge has \(Self.memberCounts.lowerBound) to \(Self.memberCounts.upperBound) frames, not \(members.count)")
        }
        guard members.indices.contains(base) else { throw invalid("the base is not one of its frames") }
        guard members[base].isIncluded else { throw invalid("the base is left out") }
        guard law >= 1, registration >= 1 else { throw invalid("no merge law or registration version") }
        var names = Set<String>()
        for member in members {
            let name = member.fileName
            guard Self.isPlainName(name) else { throw invalid("\(name) is not a file name") }
            guard (name as NSString).pathExtension.lowercased() == "arw" else { throw invalid("\(name) is not a RAW file") }
            guard names.insert(name.lowercased()).inserted else { throw invalid("\(name) is named twice") }
            guard member.byteCount > 0 else { throw invalid("\(name) has no size") }
            guard member.sha256.count == 64, member.sha256.allSatisfy({ "0123456789abcdef".contains($0) }) else {
                throw invalid("\(name) has no SHA-256")
            }
            guard member.exposureStops.isFinite else { throw invalid("\(name)'s exposure is not a number") }
            guard member.homography.count == 9, member.homography.allSatisfy(\.isFinite) else {
                throw invalid("\(name)'s homography is not nine numbers")
            }
            guard member.captureDate.map({ Self.milliseconds($0) != nil }) ?? true else { throw invalid("\(name)'s capture time") }
        }
    }

    static func isPlainName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && !name.contains(":")
            && !name.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    public func write(to url: URL) throws {
        let data = try encoded()
        if let existing = try? Data(contentsOf: url) {
            do {
                _ = try Self.decode(existing)
            } catch ReadFailure.newerVersion(let version) {
                throw ReadFailure.newerVersion(version)
            } catch {
            }
        }
        try data.write(to: url, options: .atomic)
    }

    public func encoded() throws -> Data {
        try validate()
        var text = "{\n"
        let memberTexts = members.map { member -> String in
            var fields = [
                ("byteCount", String(member.byteCount)),
                ("captureDate", member.captureDate.flatMap(Self.dateString).map(Self.quoted) ?? "null"),
                ("exposureStops", Self.number(member.exposureStops)),
                ("fileName", Self.quoted(member.fileName)),
                ("homography", "[" + member.homography.map(Self.number).joined(separator: ", ") + "]"),
                ("isIncluded", member.isIncluded ? "true" : "false"),
                ("sha256", Self.quoted(member.sha256)),
            ]
            fields.sort { $0.0 < $1.0 }
            return "    {\n" + fields.map { "      \(Self.quoted($0.0)): \($0.1)" }.joined(separator: ",\n") + "\n    }"
        }
        var fields = [
            ("base", String(base)),
            ("format", Self.quoted(Self.format)),
            ("id", Self.quoted(id.uuidString)),
            ("law", String(law)),
            ("members", "[\n" + memberTexts.joined(separator: ",\n") + "\n  ]"),
            ("registration", String(registration)),
            ("version", String(Self.currentVersion)),
        ]
        fields.sort { $0.0 < $1.0 }
        text += fields.map { "  \(Self.quoted($0.0)): \($0.1)" }.joined(separator: ",\n")
        text += "\n}\n"
        return Data(text.utf8)
    }

    /// A finite number as Swift's own shortest text for it, which reads back as the same value: `1.0`, `0.1`, `1e-05`. A
    /// negative zero is written as zero, which it equals.
    static func number(_ value: Double) -> String {
        value == 0 ? "0.0" : "\(value)"
    }

    static func quoted(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where scalar.value < 0x20: out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    private static func milliseconds(_ date: Date) -> Int64? {
        let value = (date.timeIntervalSince1970 * 1000).rounded()
        return value.isFinite ? Int64(exactly: value) : nil
    }

    static func dateString(_ date: Date) -> String? {
        guard let milliseconds = milliseconds(date) else { return nil }
        var seconds = milliseconds / 1000, fraction = milliseconds % 1000
        if fraction < 0 { seconds -= 1; fraction += 1000 }
        let whole = Date(timeIntervalSince1970: Double(seconds)).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: false))
        return String(whole.dropLast()) + String(format: ".%03lldZ", fraction)
    }

    public static func sameCapture(_ a: Date?, _ b: Date?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (a?, b?): return milliseconds(a) != nil && milliseconds(a) == milliseconds(b)
        default: return false
        }
    }

    private enum CodingKeys: String, CodingKey { case format, version, id, law, registration, base, members }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        law = try container.decode(Int.self, forKey: .law)
        registration = try container.decode(Int.self, forKey: .registration)
        base = try container.decode(Int.self, forKey: .base)
        members = try container.decode([Member].self, forKey: .members)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.format, forKey: .format)
        try container.encode(Self.currentVersion, forKey: .version)
        try container.encode(id, forKey: .id)
        try container.encode(law, forKey: .law)
        try container.encode(registration, forKey: .registration)
        try container.encode(base, forKey: .base)
        try container.encode(members, forKey: .members)
    }
}

extension MergeDocument.Member {
    public func isUnchanged(_ url: URL, info: ARWFrameInfo, stamp: SourceStamp, digests: SourceDigests = .shared) -> Bool {
        guard url.isFileURL, stamp.size == byteCount, MergeDocument.sameCapture(captureDate, info.captureDate) else { return false }
        guard let known = digests.known(url), known.source == stamp else { return true }
        return known.sha256 == sha256
    }

    public func isSame(_ url: URL, digests: SourceDigests = .shared, stopped: () -> Bool = { false }) throws -> Bool {
        guard SourceStamp.of(url)?.size == byteCount else { return false }
        let verified = try digests.digest(of: url, stopped: stopped)
        return verified.source.size == byteCount && verified.sha256 == sha256
    }
}

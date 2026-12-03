import Foundation

public struct ChannelPacket: Equatable, Sendable {
    public let message: ChannelMessage
    public let pictures: [Data]

    public init(_ message: ChannelMessage, pictures: [Data] = []) {
        self.message = message
        self.pictures = pictures
    }

    public init(replyTo id: UUID, result: AgentToolResult) {
        self.init(.reply(id: id, fields: result.fields, code: result.code,
                         pictureLengths: result.pictures.map(\.count)), pictures: result.pictures)
    }
}

public enum ChannelFramingError: Error, Equatable {
    case truncated
    case unsupportedVersion(UInt8)
    case tooLarge
    case invalidHeader
    case invalidPictures
}

public enum ChannelFraming {
    public static let version: UInt8 = 1
    public static let maxHeaderBytes = 256 * 1024
    public static let maxPictureBytes = 2 * 1024 * 1024
    public static let maxFrameBytes = 8 * 1024 * 1024
    private static let prefixBytes = 9

    public static func encode(_ packet: ChannelPacket) throws -> Data {
        var frame = Data()
        for part in try parts(of: packet) { frame.append(part) }
        return frame
    }

    public static func decode(_ data: Data) throws -> ChannelPacket {
        var offset = data.startIndex
        let packet = try read { count in
            let end = offset + min(count, data.endIndex - offset)
            defer { offset = end }
            return data.subdata(in: offset..<end)
        }
        guard let packet else { throw ChannelFramingError.truncated }
        guard offset == data.endIndex else { throw ChannelFramingError.invalidPictures }
        return packet
    }

    // One version byte, then big-endian UInt32 body and header lengths. The body is the JSON header and pictures.
    static func parts(of packet: ChannelPacket) throws -> [Data] {
        let header = try JSONEncoder().encode(WireHeader(packet.message))
        guard header.count <= maxHeaderBytes else { throw ChannelFramingError.tooLarge }
        let pictureBytes = try pictureBytes(in: packet.message, headerBytes: header.count)
        guard packet.pictures.map(\.count) == packet.message.pictureLengths else {
            throw ChannelFramingError.invalidPictures
        }
        var prefix = Data([version])
        for count in [header.count + pictureBytes, header.count] {
            var length = UInt32(count).bigEndian
            withUnsafeBytes(of: &length) { prefix.append(contentsOf: $0) }
        }
        return [prefix, header] + packet.pictures
    }

    static func read(_ readExactly: (Int) throws -> Data) throws -> ChannelPacket? {
        let prefix = try readExactly(prefixBytes)
        guard !prefix.isEmpty else { return nil }
        guard prefix.count == prefixBytes else { throw ChannelFramingError.truncated }
        let (version, bodyBytes, headerBytes) = prefix.withUnsafeBytes {
            ($0[0], Int($0.loadUnaligned(fromByteOffset: 1, as: UInt32.self).bigEndian),
             Int($0.loadUnaligned(fromByteOffset: 5, as: UInt32.self).bigEndian))
        }
        guard version == Self.version else { throw ChannelFramingError.unsupportedVersion(version) }
        guard bodyBytes <= maxFrameBytes, headerBytes <= maxHeaderBytes else {
            throw ChannelFramingError.tooLarge
        }
        guard headerBytes > 0, headerBytes <= bodyBytes else { throw ChannelFramingError.invalidHeader }
        let header = try readExactly(headerBytes)
        guard header.count == headerBytes else { throw ChannelFramingError.truncated }
        let message: ChannelMessage
        do {
            message = try JSONDecoder().decode(WireHeader.self, from: header).message()
        } catch {
            throw ChannelFramingError.invalidHeader
        }
        guard try pictureBytes(in: message, headerBytes: headerBytes) == bodyBytes - headerBytes else {
            throw ChannelFramingError.invalidPictures
        }
        let pictures = try message.pictureLengths.map { count in
            let data = try readExactly(count)
            guard data.count == count else { throw ChannelFramingError.truncated }
            return data
        }
        return ChannelPacket(message, pictures: pictures)
    }

    private static func pictureBytes(in message: ChannelMessage, headerBytes: Int) throws -> Int {
        var remaining = maxFrameBytes - headerBytes
        for length in message.pictureLengths {
            guard length > 0 else { throw ChannelFramingError.invalidPictures }
            guard length <= maxPictureBytes, length <= remaining else { throw ChannelFramingError.tooLarge }
            remaining -= length
        }
        return maxFrameBytes - headerBytes - remaining
    }
}

private extension ChannelMessage {
    var pictureLengths: [Int] {
        if case .reply(_, _, _, let lengths) = self { return lengths }
        return []
    }
}

// Tags keep integral Doubles distinct from Int64 values across Foundation's decimal conversion.
// Field arrays let the decoder reject keys a Swift dictionary would silently combine.
private enum WireValue: Codable {
    case null
    case bool(Bool)
    case integer(Int64)
    case number(Double)
    case string(String)
    case array([WireValue])
    case object([WireField])

    init(_ value: AgentValue) {
        switch value {
        case .null: self = .null
        case .bool(let bool): self = .bool(bool)
        case .integer(let integer): self = .integer(integer)
        case .number(let number): self = .number(number)
        case .string(let string): self = .string(string)
        case .array(let array): self = .array(array.map(Self.init))
        case .object(let object): self = .object(object.map(WireField.init))
        }
    }

    func value() throws -> AgentValue {
        switch self {
        case .null: .null
        case .bool(let bool): .bool(bool)
        case .integer(let integer): .integer(integer)
        case .number(let number): .number(number)
        case .string(let string): .string(string)
        case .array(let array): .array(try array.map { try $0.value() })
        case .object(let object): .object(try WireField.object(from: object))
        }
    }
}

private struct WireField: Codable {
    let name: String
    let value: WireValue

    init(name: String, value: AgentValue) {
        self.name = name
        self.value = WireValue(value)
    }

    static func object(from fields: [Self]) throws -> AgentObject {
        var object: AgentObject = [:]
        for field in fields {
            guard object[field.name] == nil else { throw ChannelFramingError.invalidHeader }
            object[field.name] = try field.value.value()
        }
        return object
    }
}

private enum WireHeader: Codable {
    case hello(stamp: BuildStamp, hostName: String?)
    case ready(stamp: BuildStamp)
    case call(id: UUID, tool: String, arguments: [WireField])
    case cancel(id: UUID)
    case progress(id: UUID, completed: Double, total: Double?)
    case reply(id: UUID, fields: [WireField], code: AgentCode?, pictureLengths: [Int])
    case accessEnded(code: AgentCode)

    init(_ message: ChannelMessage) {
        switch message {
        case .hello(let stamp, let name): self = .hello(stamp: stamp, hostName: name)
        case .ready(let stamp): self = .ready(stamp: stamp)
        case .call(let call): self = .call(id: call.id, tool: call.tool, arguments: call.arguments.map(WireField.init))
        case .cancel(let id): self = .cancel(id: id)
        case .progress(let id, let completed, let total): self = .progress(id: id, completed: completed, total: total)
        case .reply(let id, let fields, let code, let lengths):
            self = .reply(id: id, fields: fields.map(WireField.init), code: code, pictureLengths: lengths)
        case .accessEnded(let code): self = .accessEnded(code: code)
        }
    }

    func message() throws -> ChannelMessage {
        switch self {
        case .hello(let stamp, let name): .hello(stamp: stamp, hostName: name)
        case .ready(let stamp): .ready(stamp: stamp)
        case .call(let id, let tool, let fields):
            .call(AgentCall(id: id, tool: tool, arguments: try WireField.object(from: fields)))
        case .cancel(let id): .cancel(id: id)
        case .progress(let id, let completed, let total): .progress(id: id, completed: completed, total: total)
        case .reply(let id, let fields, let code, let lengths):
            .reply(id: id, fields: try WireField.object(from: fields), code: code, pictureLengths: lengths)
        case .accessEnded(let code): .accessEnded(code: code)
        }
    }
}

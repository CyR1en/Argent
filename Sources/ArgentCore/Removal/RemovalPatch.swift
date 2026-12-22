import Compression
import CryptoKit
import Foundation

public struct RemovalPatch: Sendable, Equatable {
    public struct Box: Sendable, Equatable, Hashable, Codable {
        public static let limit = 1 << 16
        public let x: Int, y: Int, width: Int, height: Int
        public init(x: Int, y: Int, width: Int, height: Int) throws {
            guard x >= 0, y >= 0, width > 0, height > 0, width <= Self.limit, height <= Self.limit,
                  x <= Self.limit - width, y <= Self.limit - height else {
                throw RemovalError.invalid("a patch's box lies inside the frame")
            }
            self.x = x; self.y = y; self.width = width; self.height = height
        }
        private enum CodingKeys: String, CodingKey { case x, y, width, height }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            try self.init(x: c.decode(Int.self, forKey: .x), y: c.decode(Int.self, forKey: .y),
                          width: c.decode(Int.self, forKey: .width), height: c.decode(Int.self, forKey: .height))
        }
    }

    public struct Notes: Sendable, Equatable, Codable {
        public var engine: String?
        public var weights: String?
        public var steps: Int?
        public var guidance: Float?
        public var seed: UInt64?
        public var decoder: String?
        public var frameWidth: Int?
        public var frameHeight: Int?
        public var face: [Float]?
        public var made: Date?
        public var growth: Int?

        public static let none = Notes()
        public init(engine: String? = nil, weights: String? = nil, steps: Int? = nil, guidance: Float? = nil, seed: UInt64? = nil,
                    decoder: String? = nil, frameWidth: Int? = nil, frameHeight: Int? = nil, face: [Float]? = nil, made: Date? = nil,
                    growth: Int? = nil) {
            self.engine = engine; self.weights = weights; self.steps = steps; self.guidance = guidance; self.seed = seed
            self.decoder = decoder; self.frameWidth = frameWidth; self.frameHeight = frameHeight; self.face = face; self.made = made
            self.growth = growth
        }
    }

    public static let shortSide = 512
    public static let longSideLimit = 1344
    public static let sideMultiple = 16
    public static let leastWorkingSide = 64

    public let box: Box
    public let width: Int
    public let height: Int
    public let rgb: [Float16]
    public let objectAlpha: [UInt8]
    public let effectsAlpha: [UInt8]
    public var notes: Notes
    public let identity: PatchID

    public var ref: PatchRef { try! PatchRef(id: identity, width: width, height: height) }

    public var isSoftAtFullSize: Bool { min(box.width, box.height) > 2 * min(width, height) }

    public init(box: Box, width: Int, height: Int, rgb: [Float16], objectAlpha: [UInt8], effectsAlpha: [UInt8],
                notes: Notes = .none) throws {
        guard PatchRef.sideRange.contains(width), PatchRef.sideRange.contains(height) else {
            throw RemovalError.invalid("a patch's sides are \(PatchRef.sideRange.lowerBound) to \(PatchRef.sideRange.upperBound) pixels")
        }
        guard rgb.count == width * height * 3, objectAlpha.count == width * height, effectsAlpha.count == width * height else {
            throw RemovalError.invalid("a patch's planes are its width by its height")
        }
        let infinity = Float16.infinity.bitPattern
        let strays = rgb.withUnsafeBufferPointer { $0.reduce(0) { $0 + ($1.bitPattern & infinity == infinity ? 1 : 0) } }
        guard strays == 0 else { throw RemovalError.invalid("a patch's pixels are finite") }
        self.box = box; self.width = width; self.height = height
        self.rgb = rgb; self.objectAlpha = objectAlpha; self.effectsAlpha = effectsAlpha; self.notes = notes
        identity = Self.identity(box: box, width: width, height: height, rgb: rgb, objectAlpha: objectAlpha, effectsAlpha: effectsAlpha)
    }

    private static func identity(box: Box, width: Int, height: Int, rgb: [Float16], objectAlpha: [UInt8], effectsAlpha: [UInt8]) -> PatchID {
        var hash = SHA256()
        for value in [box.x, box.y, box.width, box.height, width, height] {
            withUnsafeBytes(of: UInt32(value).littleEndian) { hash.update(bufferPointer: $0) }
        }
        rgb.withUnsafeBytes { hash.update(bufferPointer: $0) }
        objectAlpha.withUnsafeBytes { hash.update(bufferPointer: $0) }
        effectsAlpha.withUnsafeBytes { hash.update(bufferPointer: $0) }
        return PatchID(hex: hash.finalize().map { String(format: "%02x", $0) }.joined())!
    }

    public static let magic = Data("ARGENT-PATCH-1\n".utf8)
    static let headerLimit = 1 << 16

    private struct Header: Codable {
        var box: Box
        var width: Int
        var height: Int
        var notes: Notes
        var rgb: Int
        var object: Int
        var effects: Int
    }

    public func encoded() throws -> Data {
        let planes = [rgb.withUnsafeBytes { Data($0) }, Data(objectAlpha), Data(effectsAlpha)].map(Self.compressed)
        guard let red = planes[0], let object = planes[1], let effects = planes[2] else {
            throw RemovalError.invalid("a patch's planes could not be compressed")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let header = try encoder.encode(Header(box: box, width: width, height: height, notes: notes,
                                               rgb: red.count, object: object.count, effects: effects.count))
        var out = Self.magic
        withUnsafeBytes(of: UInt32(header.count).littleEndian) { out.append(contentsOf: $0) }
        out.append(header)
        out.append(red); out.append(object); out.append(effects)
        return out
    }

    public init(decoding data: Data) throws {
        let data = Data(data)
        let start = Self.magic.count + 4
        guard data.count >= start, data.prefix(Self.magic.count) == Self.magic else { throw RemovalError.invalid("not a patch file") }
        let length = Int(data[Self.magic.count..<start].enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) })
        guard length <= Self.headerLimit, data.count >= start + length else { throw RemovalError.invalid("a patch file's header is cut short") }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let header = try? decoder.decode(Header.self, from: data[start..<start + length]) else {
            throw RemovalError.invalid("a patch file's header cannot be read")
        }
        guard PatchRef.sideRange.contains(header.width), PatchRef.sideRange.contains(header.height),
              header.rgb >= 0, header.object >= 0, header.effects >= 0,
              header.rgb <= data.count - (start + length),
              header.object <= data.count - (start + length) - header.rgb,
              header.effects == data.count - (start + length) - header.rgb - header.object else {
            throw RemovalError.invalid("a patch file's planes are not the length its header says")
        }
        let count = header.width * header.height
        var offset = start + length
        func plane(_ stored: Int, bytes: Int) throws -> Data {
            defer { offset += stored }
            guard let plane = Self.expanded(data[offset..<offset + stored], to: bytes) else {
                throw RemovalError.invalid("a patch file's plane does not unpack to its size")
            }
            return plane
        }
        let red = try plane(header.rgb, bytes: count * 3 * MemoryLayout<Float16>.size)
        let object = try plane(header.object, bytes: count), effects = try plane(header.effects, bytes: count)
        let rgb = red.withUnsafeBytes { Array($0.bindMemory(to: Float16.self)) }
        try self.init(box: header.box, width: header.width, height: header.height, rgb: rgb,
                      objectAlpha: [UInt8](object), effectsAlpha: [UInt8](effects), notes: header.notes)
    }

    private static func compressed(_ plane: Data) -> Data? {
        // LZFSE stores what it cannot shrink with a small overhead; this is room for it.
        let capacity = plane.count + plane.count / 16 + 4096
        var out = Data(count: capacity)
        let written = out.withUnsafeMutableBytes { target in
            plane.withUnsafeBytes { source in
                compression_encode_buffer(target.bindMemory(to: UInt8.self).baseAddress!, capacity,
                                          source.bindMemory(to: UInt8.self).baseAddress!, plane.count, nil, COMPRESSION_LZFSE)
            }
        }
        guard written > 0 else { return nil }
        out.removeSubrange(written...)
        return out
    }

    private static func expanded(_ stored: Data, to bytes: Int) -> Data? {
        guard !stored.isEmpty else { return nil }
        var out = Data(count: bytes + 1)
        let written = out.withUnsafeMutableBytes { target in
            stored.withUnsafeBytes { source in
                compression_decode_buffer(target.bindMemory(to: UInt8.self).baseAddress!, bytes + 1,
                                          source.bindMemory(to: UInt8.self).baseAddress!, stored.count, nil, COMPRESSION_LZFSE)
            }
        }
        guard written == bytes else { return nil }
        out.removeSubrange(bytes...)
        return out
    }
}

public protocol RemovalPatchSource: Sendable {
    func patch(_ ref: PatchRef) -> RemovalPatch?
}

public struct FixedPatchSource: RemovalPatchSource {
    private let patches: [PatchID: RemovalPatch]
    public init(_ patches: [RemovalPatch]) {
        self.patches = Dictionary(patches.map { ($0.identity, $0) }, uniquingKeysWith: { first, _ in first })
    }
    public func patch(_ ref: PatchRef) -> RemovalPatch? {
        patches[ref.id].flatMap { $0.width == ref.width && $0.height == ref.height ? $0 : nil }
    }
}

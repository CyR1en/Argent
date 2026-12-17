import Foundation
import Metal

final class PresenceAnalysis: @unchecked Sendable {
    struct Parts: OptionSet, Sendable, Hashable {
        let rawValue: Int
        static let texture = Parts(rawValue: 1 << 0)
        static let clarity = Parts(rawValue: 1 << 1)
        static let haze = Parts(rawValue: 1 << 2)

        static func read(by control: Presence.Control) -> Parts {
            switch control {
            case .texture: .texture
            case .clarity: .clarity
            case .dehaze: .haze
            case .vibrance, .saturation: []
            }
        }

        static func needed(by presence: Presence) -> Parts {
            Presence.Control.allCases.reduce(into: []) { parts, control in
                if presence.value(for: control) != 0 { parts.formUnion(read(by: control)) }
            }
        }
    }

    struct ClarityFields {
        let positive: MTLTexture
        let negative: MTLTexture
    }

    struct TextureBand {
        let coefficients: MTLTexture
        let field: ToneBaseParameters
    }

    struct HazeEstimate {
        let transmission: MTLTexture
        let airlight: SIMD3<Float>
    }

    struct Key: Hashable {
        let decode: MaskGuideID
        let version: String
    }

    let key: Key
    let clarity: ClarityFields?
    let texture: TextureBand?
    let haze: HazeEstimate?
    let bytes: Int

    init(key: Key, clarity: ClarityFields? = nil, texture: TextureBand? = nil, haze: HazeEstimate? = nil) {
        self.key = key
        self.clarity = clarity
        self.texture = texture
        self.haze = haze
        bytes = (clarity?.positive.allocatedSize ?? 0) + (clarity?.negative.allocatedSize ?? 0)
            + (texture?.coefficients.allocatedSize ?? 0) + (haze?.transmission.allocatedSize ?? 0)
    }

    var parts: Parts {
        var parts: Parts = []
        if clarity != nil { parts.insert(.clarity) }
        if texture != nil { parts.insert(.texture) }
        if haze != nil { parts.insert(.haze) }
        return parts
    }
}

protocol PresenceAnalysisBuilding: Sendable {
    func clarity(of frame: LinearFrame, constants: PresenceConstants) throws -> PresenceAnalysis.ClarityFields
    func texture(of frame: LinearFrame, constants: PresenceConstants) throws -> PresenceAnalysis.TextureBand
    func haze(of frame: LinearFrame, constants: PresenceConstants) throws -> PresenceAnalysis.HazeEstimate
}

public final class PresenceAnalyses: @unchecked Sendable {
    public struct Statistics: Sendable, Equatable {
        public var hits = 0
        public var clarityBuilds = 0
        public var textureBuilds = 0
        public var hazeBuilds = 0
        public var unkept = 0
        public var evictions = 0
        public var builds: Int { clarityBuilds + textureBuilds + hazeBuilds }
    }

    public static let defaultMaximumBytes = 168 << 20
    public static let developRunningMaximumBytes = 84 << 20
    public static let keptMinimumLongSide = 1024
    public static let textureWorkingSetBudget = 28 << 20
    static let clarityTexturesWhileMade = 4
    static let hazeWorkingBytesPerTexel = 8 + 2 * 4 + 3 * 16 + 4

    private let builder: any PresenceAnalysisBuilding
    private let lock = NSLock()
    private var entries: [PresenceAnalysis] = []
    private var limit: Int
    private var counts = Statistics()

    init(builder: any PresenceAnalysisBuilding, maximumBytes: Int = PresenceAnalyses.defaultMaximumBytes) {
        self.builder = builder
        self.limit = maximumBytes
    }

    func analysis(of frame: LinearFrame, parts: PresenceAnalysis.Parts, constants: PresenceConstants) throws -> PresenceAnalysis {
        try lock.withLock {
            let key = PresenceAnalysis.Key(decode: frame.maskGuide, version: constants.version)
            let index = entries.firstIndex { $0.key == key }
            if let index, entries[index].parts.isSuperset(of: parts) {
                counts.hits += 1
                if index == entries.count - 1 { return entries[index] }
                let hit = entries.remove(at: index)
                entries.append(hit)
                return hit
            }
            let kept = index.map { entries[$0] }
            let missing = parts.subtracting(kept?.parts ?? [])
            let texture = missing.contains(.texture) ? try builder.texture(of: frame, constants: constants) : nil
            if texture != nil { counts.textureBuilds += 1 }
            let clarity = missing.contains(.clarity) ? try builder.clarity(of: frame, constants: constants) : nil
            if clarity != nil { counts.clarityBuilds += 1 }
            let haze = missing.contains(.haze) ? try builder.haze(of: frame, constants: constants) : nil
            if haze != nil { counts.hazeBuilds += 1 }
            let made = PresenceAnalysis(key: key, clarity: kept?.clarity ?? clarity,
                                       texture: kept?.texture ?? texture, haze: kept?.haze ?? haze)
            if let index { entries.remove(at: index) }
            if max(frame.width, frame.height) >= Self.keptMinimumLongSide {
                entries.append(made)
                evict(to: limit)
            }
            if entries.last !== made { counts.unkept += 1 }
            return made
        }
    }

    public var statistics: Statistics { lock.withLock { counts } }
    public var residentBytes: Int { lock.withLock { entries.reduce(0) { $0 + $1.bytes } } }
    public var maximumBytes: Int {
        get { lock.withLock { limit } }
        set { lock.withLock { limit = newValue; evict(to: newValue) } }
    }

    public func removeAll() { lock.withLock { evict(to: 0) } }

    private func evict(to bytes: Int) {
        var held = entries.reduce(0) { $0 + $1.bytes }
        while held > bytes, !entries.isEmpty {
            held -= entries.removeFirst().bytes
            counts.evictions += 1
        }
    }

    /// What making and holding `presence`'s analysis adds to a develop of a `width` by `height` picture at its peak, for the develop's
    /// memory gate (`DevelopBudget.presenceCost`): each part kept through the render and each part's working textures, all counted,
    /// since Metal gives a texture back 0.1 to 0.25 s after its release, and a sixteenth more for Metal's rounding of each allocation.
    public static func developBytes(_ presence: Presence, width: Int, height: Int) -> Int {
        let parts = PresenceAnalysis.Parts.needed(by: presence)
        guard !parts.isEmpty, let constants = PresenceConstants.named(presence.version) else { return 0 }
        func texels(_ field: ToneBaseParameters) -> Int {
            let size = field.fieldSize(width: width, height: height)
            return size.width * size.height
        }
        var bytes = 0
        if parts.contains(.texture) {
            let long = max(width, height)
            bytes += texels(constants.texture.field(decodeLongSide: long, fullLongSide: long)) * 8 + textureWorkingSetBudget
        }
        if parts.contains(.clarity) {
            let field = max(texels(constants.clarity.positiveField), texels(constants.clarity.negativeField))
            bytes += clarityTexturesWhileMade * field * 8
        }
        if parts.contains(.haze) {
            bytes += texels(constants.dehaze.guide) * (8 + hazeWorkingBytesPerTexel)
        }
        return bytes + bytes / 16
    }
}

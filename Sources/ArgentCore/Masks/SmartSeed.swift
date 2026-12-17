import Foundation

// A smart mask's seed is a measurement stored with the edit (masking plan section 3, "Why store the result"): the 8-bit raster a
// model returned, at the model's own size, and what made it. Apple's segmentation requests have one revision each and a
// converted model is tied to the OS build, so nothing can be pinned but the pixels: a saved seed is never made again by itself.

public struct SmartSeed: Sendable, Equatable {
    public static let selectedLevel: UInt8 = 128

    public let kind: SmartKind
    public let raster: MaskRaster
    public let provenance: RasterProvenance
    public let edge: SmartEdge

    public init(kind: SmartKind, raster: MaskRaster, provenance: RasterProvenance, edge: SmartEdge = .guided) {
        self.kind = kind; self.raster = raster; self.provenance = provenance; self.edge = edge
    }

    public func selection(frame: MaskFrame) -> SmartSelection { SmartSelection(kind: kind, raster: raster.ref, frame: frame, edge: edge) }

    public static func sky(_ seed: SkySeed, decision: WaterVeto.Decision, picture: AppleSegmentation.Picture,
                           source: SeedSource) -> SmartResult {
        var parameters = decision.parameters
        parameters["seed"] = "clip(sky, 0, \(SkySeed.clip)) / \(SkySeed.clip), cropped from the square"
        parameters.merge(seed.model.parameters(prefix: "model")) { a, _ in a }
        if let square = seed.square { parameters["model.square"] = square }
        let provenance = source.provenance(engine: "coreai:\(seed.model.recipeID)",
                                           revision: "\(seed.model.recipeID)@sha256:\(seed.model.weightsSHA256)",
                                           parameters: parameters, picture: picture)
        let raster = WaterVeto.quantize(seed.values, width: seed.width, height: seed.height)
        guard raster.plane.contains(where: { $0 >= selectedLevel }) else { return .nothingFound(.sky, provenance) }
        return .seed(SmartSeed(kind: .sky, raster: raster, provenance: provenance))
    }

    public static func sky(_ seed: SkySeed, picture: AppleSegmentation.Picture, source: SeedSource, gate: WaterScore,
                           water: () async throws -> WaterMap) async rethrows -> SmartResult {
        let (vetoed, decision) = try await WaterVeto.apply(to: seed, gate: gate, water: water)
        return sky(vetoed, decision: decision, picture: picture, source: source)
    }
}

public enum SmartResult: Sendable, Equatable {
    case seed(SmartSeed)
    case nothingFound(SmartKind, RasterProvenance)

    public var seed: SmartSeed? { if case .seed(let seed) = self { return seed } else { return nil } }
    public var kind: SmartKind {
        switch self {
        case .seed(let seed): return seed.kind
        case .nothingFound(let kind, _): return kind
        }
    }
    public var provenance: RasterProvenance {
        switch self {
        case .seed(let seed): return seed.provenance
        case .nothingFound(_, let provenance): return provenance
        }
    }

    public static func nothingFoundMessage(_ kind: SmartKind) -> String {
        switch kind {
        case .sky: return "No sky found in this frame"
        case .subject: return "No subject found in this frame"
        case .person: return "No people found in this frame"
        case .background: return "No subject found in this frame, so no background"
        }
    }
}

public struct SeedSource: Sendable, Equatable {
    public static let inputKind = "neutral-print"

    public var sourceSHA256: String
    public var decoderVersion: String?
    public var pinsVersion: String?
    public var app: String
    public var created: Date
    public var operatingSystem: String

    public init(sourceSHA256: String, decoderVersion: String? = nil, pinsVersion: String? = nil, app: String,
                created: Date = Date(), operatingSystem: String = ProcessInfo.processInfo.operatingSystemVersionString) {
        self.sourceSHA256 = sourceSHA256; self.decoderVersion = decoderVersion; self.pinsVersion = pinsVersion
        self.app = app; self.created = created; self.operatingSystem = operatingSystem
    }

    func provenance(engine: String, revision: some CustomStringConvertible, parameters: [String: String],
                    picture: AppleSegmentation.Picture) -> RasterProvenance {
        var parameters = parameters
        parameters["input.sha256"] = picture.sha256
        return RasterProvenance(engine: engine, engineRevision: revision.description, parameters: parameters,
                                operatingSystem: operatingSystem, app: app,
                                input: .init(kind: Self.inputKind, decoderVersion: decoderVersion, pinsVersion: pinsVersion,
                                             width: picture.width, height: picture.height, colorSpace: "sRGB",
                                             sourceSHA256: sourceSHA256),
                                created: created)
    }
}

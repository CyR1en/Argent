import ArgentCore
import Foundation
import ImageIO
import Vision

public final class BundledSmartMasks: SmartMaskEngine, @unchecked Sendable {
    struct PictureKey: Hashable, Sendable {
        let scene: String
        let generation: UInt64
    }

    struct Picture: @unchecked Sendable {
        let key: PictureKey
        let frame: Frame
        let input: MaskInputPicture
        let vision: AppleSegmentation.Picture
    }

    static let keptPictures = 2

    public let models: MaskModels
    private let films: FilmPreviews
    private let app: String
    private let lock = NSLock()
    private var pictures: [Picture] = []
    private let making = SharedWork<PictureKey, Picture>()
    private var releasedModels = false

    public init(films: FilmPreviews, models: MaskModels, app: String) {
        self.films = films
        self.models = models
        self.app = app
    }

    public func availability(of kind: SmartKind) -> SmartAvailability {
        switch kind {
        case .sky:
            let vision = Self.visionAvailability(VNClassifyImageRequest.self, revision: VNClassifyImageRequestRevision2, for: "Sky")
            guard vision.isAvailable else { return vision }
            return Self.modelAvailability(models.status(of: MaskModels.skyModels), for: kind)
        case .subject, .background:
            let vision = Self.visionAvailability(VNGenerateForegroundInstanceMaskRequest.self,
                                                 revision: VNGenerateForegroundInstanceMaskRequestRevision1, for: kind.title)
            guard vision.isAvailable else { return vision }
            return Self.modelAvailability(models.status(of: MaskModels.subjectModels), for: kind)
        case .person:
            return Self.visionAvailability(VNGeneratePersonSegmentationRequest.self,
                                           revision: VNGeneratePersonSegmentationRequestRevision1, for: "Person")
        }
    }

    private static func modelAvailability(_ status: MaskModels.ModelsStatus, for kind: SmartKind) -> SmartAvailability {
        switch status {
        case .ready: return .available
        case .needsDownload: return .needsModels(Self.needsModels(kind))
        case .invalid(let error): return .unavailable(error.description)
        }
    }

    public var pins: SmartModelPins {
        SmartModelPins(sky: (try? models.identity(of: .sky)).map(ModelProvenance.init), water: (try? models.identity(of: .water)).map(ModelProvenance.init),
                       skySquare: SkyModelRunner.squareRecipe,
                       subject: models.isSubjectAvailable ? (try? models.identity(of: .subject)).map(ModelProvenance.init) : nil,
                       matte: models.isSubjectAvailable ? (try? models.identity(of: .matte)).map(ModelProvenance.init) : nil)
    }

    public static func needsModels(_ kind: SmartKind) -> String {
        "\(kind.title) needs the mask models, a one-time download. Click to see their licences and download them."
    }

    private static func visionAvailability(_ request: VNRequest.Type, revision: Int, for title: String) -> SmartAvailability {
        request.supportedRevisions.contains(revision)
            ? .available : .unavailable("\(title) needs a Vision request this version of macOS does not have.")
    }

    public func pictureKey(of frame: Frame, lens: LensSettings) -> String? { films.key(frame, lens: lens) }

    public func picture(of frame: Frame, lens: LensSettings, stopped: @escaping @Sendable () -> Bool) async -> SmartPictureHandle? {
        var previous: FilmPreviews.MaskInputRequest?
        while !stopped(), let request = films.maskInputRequest(frame, retrying: previous) {
            previous = request
            guard !stopped(), !Task.isCancelled else { return nil }
            guard films.isCurrent(request) else { continue }
            if let picture = await picture(for: request, lens: lens, stopped: stopped) { return picture }
        }
        return nil
    }

    private func picture(for request: FilmPreviews.MaskInputRequest, lens: LensSettings,
                         stopped: @Sendable () -> Bool) async -> SmartPictureHandle? {
        let frame = request.snapshot.frame
        let films = films
        let key = PictureKey(scene: films.key(request.snapshot, lens: lens), generation: request.generation)
        if let found = lock.withLock({ pictures.last(where: { $0.key == key }) }) {
            guard !Task.isCancelled, !stopped(), films.isCurrent(request) else { return nil }
            return SmartPictureHandle(frame: frame.url, content: found)
        }
        let made = await making.value(for: key, priority: .userInitiated) { () -> Picture? in
            guard let input = await films.maskInputPicture(request, lens: lens), let vision = try? AppleSegmentation.Picture(input.image) else {
                return nil
            }
            return Picture(key: key, frame: request.snapshot.frame, input: input, vision: vision)
        }
        guard let made, !Task.isCancelled, !stopped() else { return nil }
        let current = lock.withLock {
            guard films.isCurrent(request) else { return false }
            if !pictures.contains(where: { $0.key == key }) {
                pictures.append(made)
                if pictures.count > Self.keptPictures { pictures.removeFirst(pictures.count - Self.keptPictures) }
            }
            return true
        }
        guard current else { return nil }
        return SmartPictureHandle(frame: frame.url, content: made)
    }

    public func releasePictures() { lock.withLock { pictures = [] } }

    public func find(_ kind: SmartKind, on handle: SmartPictureHandle, frame _: Frame, sourceSHA256: String,
                     stage: @escaping @Sendable (SmartStage) -> Void) async throws -> (SmartResult, MaskFrame) {
        guard let picture = handle.content as? Picture else { throw MaskError.invalid("a picture this engine did not make") }
        let source = SeedSource(sourceSHA256: sourceSHA256, decoderVersion: picture.input.source.pinsDecoderVersion ?? picture.input.source.decoderVersion,
                                pinsVersion: picture.input.source.pinsVersion, app: app)
        let maskFrame = try Self.maskFrame(of: picture.frame, picture: picture.input)
        switch kind {
        case .subject, .background: return (try await subject(picture, source: source, stage: stage), maskFrame)
        case .person: return (try AppleSegmentation.person(picture.vision, source: source), maskFrame)
        case .sky: return (try await sky(picture, source: source, stage: stage), maskFrame)
        }
    }

    private func subject(_ picture: Picture, source: SeedSource, stage: @escaping @Sendable (SmartStage) -> Void) async throws -> SmartResult {
        if let missing = models.subjectMissing { throw missing }
        let visionResult = try AppleSegmentation.subject(picture.vision, source: source)
        if models.needsPreparation {
            stage(.preparing(0))
            try await models.prepare { progress in stage(.preparing(progress.fraction)) }
            stage(.finding)
        }
        lock.withLock { releasedModels = true }
        let rule = LowLightRule.decide(Self.metadata(of: picture.frame), medianLuminance: picture.input.medianLuminance)
        let models = models, input = picture.input
        let steps = SmartSeed.SubjectModels(
            region: ModelProvenance(try models.identity(of: .subject)), gate: ModelProvenance(try models.identity(of: .water)), matte: ModelProvenance(try models.identity(of: .matte)),
            runRegion: { try await models.subject(for: input) },
            runGate: { try await models.water(for: input) },
            runMatte: { try await models.matte(seed: $0, on: input) })
        return try await SmartSeed.subject(vision: visionResult, picture: picture.vision, source: source, rule: rule, models: steps)
    }

    static func metadata(of frame: Frame) -> LowLightRule.Metadata {
        var meta = LowLightRule.Metadata(iso: frame.info.iso.map(Double.init), exposureTime: frame.info.exposureTime, fNumber: frame.info.fNumber)
        guard meta.iso == nil || meta.exposureTime == nil || meta.fNumber == nil,
              let source = CGImageSourceCreateWithURL(frame.baseURL as CFURL, nil),
              let all = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return meta }
        let exif = all[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let isos = (exif[kCGImagePropertyExifISOSpeedRatings] as? [Double])
            ?? [exif[kCGImagePropertyExifRecommendedExposureIndex], exif[kCGImagePropertyExifISOSpeed], exif[kCGImagePropertyExifStandardOutputSensitivity]].compactMap { $0 as? Double }
        if meta.iso == nil, let iso = isos.first { meta.iso = iso }
        if meta.exposureTime == nil { meta.exposureTime = exif[kCGImagePropertyExifExposureTime] as? Double }
        if meta.fNumber == nil { meta.fNumber = exif[kCGImagePropertyExifFNumber] as? Double }
        return meta
    }

    public func takeReleasedModels() -> Bool {
        lock.withLock {
            let released = releasedModels
            releasedModels = false
            return released
        }
    }

    private func sky(_ picture: Picture, source: SeedSource, stage: @escaping @Sendable (SmartStage) -> Void) async throws -> SmartResult {
        if let missing = models.skyMissing { throw missing }
        if models.needsPreparation {
            stage(.preparing(0))
            try await models.prepare { progress in stage(.preparing(progress.fraction)) }
            stage(.finding)
        }
        let outputs = try await models.sky(for: picture.input)
        let da3 = ModelProvenance(try models.identity(of: .sky))
        let crop = ModelSquare.crop(outputs.sky, planeSide: SkyModelRunner.side, layout: outputs.layout)
        let seed = try SkySeed(skyHead: crop, width: outputs.layout.contentWidth, height: outputs.layout.contentHeight, model: da3,
                               square: outputs.squareRecipe)
        let gate = try AppleSegmentation.waterScore(picture.vision)
        let models = models
        return try await SmartSeed.sky(seed, picture: picture.vision, source: source, gate: gate) {
            stage(.checkingWater)
            let maps = try await models.water(for: picture.input)
            let eomt = ModelProvenance(try models.identity(of: .water))
            return try WaterMap(side: EomtModelRunner.mapSide, values: maps.water, square: EomtModelRunner.side,
                                contentWidth: maps.layout.contentWidth, contentHeight: maps.layout.contentHeight,
                                originX: maps.layout.originX, originY: maps.layout.originY, model: eomt, mapsSHA256: maps.digest)
        }
    }

    public func unloadSky() async -> Bool {
        let loaded = await models.skyRunner.isLoaded
        if loaded { await models.unloadSky() }
        return loaded
    }

    static func maskFrame(of frame: Frame, picture: MaskInputPicture) throws -> MaskFrame {
        let source = picture.source
        return try FilmPreviews.maskFrame(of: frame, pictureWidth: source.pictureWidth, pictureHeight: source.pictureHeight,
                                          decoderVersion: source.decoderVersion, lensCorrection: source.lensCorrection, geometry: source.geometry)
    }
}

extension ModelProvenance {
    public init(_ identity: MaskModelIdentity) {
        self.init(recipeID: identity.recipeID, weightsSHA256: identity.weightsSHA256, canarySHA256: identity.canarySHA256,
                  fileSHA256: identity.fileSHA256, options: identity.options)
    }
}

extension SmartKind {
    public var title: String { rawValue.capitalized }
}

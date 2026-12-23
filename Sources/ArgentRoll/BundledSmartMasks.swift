import ArgentCore
import CoreGraphics
import Foundation
import ImageIO
import Vision

public final class BundledSmartMasks: SmartMaskEngine, @unchecked Sendable {
    struct PictureKey: Hashable, Sendable {
        let scene: String
        let generation: UInt64
    }

    private struct MakingKey: Hashable, Sendable {
        let picture: PictureKey
        let ahead: Bool
    }

    struct Picture: @unchecked Sendable {
        let key: PictureKey
        let frame: Frame
        let input: MaskInputPicture
        let vision: AppleSegmentation.Picture
        /// Read with the picture: by the time a click is answered the file may be another.
        let metadata: LowLightRule.Metadata
        /// Asked for by a click or a tab. One made ahead is the frame's only while `FilmPreviews` says its picture still is.
        var isAsked = false
    }

    /// Of those asked for. One more may be here that was made ahead.
    static let keptPictures = 2

    public let models: MaskModels
    private let films: FilmPreviews
    private let app: String
    private let lock = NSLock()
    private var pictures: [Picture] = []
    private let making = SharedWork<MakingKey, Picture>()
    private var releasedModels = false
    private var visionIsWarm = false
    /// Loads a click's next model while the one before it runs. A Mac with less memory holds one at a time.
    private let loadsAhead: Bool

    public init(films: FilmPreviews, models: MaskModels, app: String, memory: UInt64 = ProcessInfo.processInfo.physicalMemory) {
        loadsAhead = memory >= 16 << 30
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
        await picture(of: frame, lens: lens, ahead: false, stopped: stopped)
    }

    public func readyPicture(of frame: Frame, lens: LensSettings, stopped: @escaping @Sendable () -> Bool) async {
        _ = await picture(of: frame, lens: lens, ahead: true, stopped: stopped)
    }

    private func picture(of frame: Frame, lens: LensSettings, ahead: Bool, stopped: @escaping @Sendable () -> Bool) async -> SmartPictureHandle? {
        var previous: FilmPreviews.MaskInputRequest?
        while !stopped(), let request = films.maskInputRequest(frame, retrying: previous) {
            previous = request
            guard !stopped(), !Task.isCancelled else { return nil }
            guard films.isCurrent(request) else { continue }
            if let picture = await picture(for: request, lens: lens, ahead: ahead, stopped: stopped) { return picture }
        }
        return nil
    }

    private func picture(for request: FilmPreviews.MaskInputRequest, lens: LensSettings, ahead: Bool,
                         stopped: @Sendable () -> Bool) async -> SmartPictureHandle? {
        let frame = request.snapshot.frame
        let films = films
        let key = PictureKey(scene: films.key(request.snapshot, lens: lens), generation: request.generation)
        if let found = lock.withLock({ pictures.last(where: { $0.key == key && $0.isAsked }) }) {
            guard !Task.isCancelled, !stopped(), films.isCurrent(request) else { return nil }
            return SmartPictureHandle(frame: frame.url, content: found)
        }
        let made = await making.value(for: MakingKey(picture: key, ahead: ahead), priority: ahead ? .utility : .userInitiated) { [self] () -> Picture? in
            guard let input = await films.maskInputPicture(request, lens: lens, priority: ahead ? .veryLow : .high, ahead: ahead) else { return nil }
            if let same = lock.withLock({ pictures.last(where: { $0.key == key && $0.input.image === input.image }) }) { return same }
            guard let vision = try? AppleSegmentation.Picture(input.image) else { return nil }
            let metadata = Self.metadata(of: request.snapshot.frame)
            guard request.snapshot.isCurrent else { return nil }
            return Picture(key: key, frame: request.snapshot.frame, input: input, vision: vision, metadata: metadata)
        }
        guard let made, !Task.isCancelled, !stopped() else { return nil }
        let current = lock.withLock {
            guard films.isCurrent(request) else { return false }
            if !pictures.contains(where: { $0.key == key && $0.isAsked }) {
                pictures.removeAll { $0.key == key }
                pictures.append(made)
                pictures[pictures.count - 1].isAsked = !ahead
                trim()
            }
            return true
        }
        guard current else { return nil }
        return SmartPictureHandle(frame: frame.url, content: made)
    }

    private func trim() {
        func drop(_ kept: Int, isAsked: Bool) {
            while pictures.count(where: { $0.isAsked == isAsked }) > kept, let first = pictures.firstIndex(where: { $0.isAsked == isAsked }) {
                pictures.remove(at: first)
            }
        }
        drop(Self.keptPictures, isAsked: true)
        drop(1, isAsked: false)
    }

    public func releasePictures() { lock.withLock { pictures = [] } }

    public func setPicturesAside() {
        lock.withLock {
            for index in pictures.indices { pictures[index].isAsked = false }
            trim()
        }
    }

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
        try await prepare(stage: stage)
        lock.withLock { releasedModels = true }
        let models = models, input = picture.input
        // Vision looks at the picture while the region model does, and what comes after the region is loaded by the time it is found.
        let findRegion: @Sendable () async throws -> S3odOutputs = { try await models.subject(for: input, keepLoaded: Self.keeps(.subject)) }
        let region = loadsAhead ? Task { try await findRegion() } : nil
        var early: [Task<Void, any Error>] = []
        func finish() async {
            region?.cancel()
            _ = await region?.result
            for load in early { _ = await load.result }
            for model in [BundledMaskModel.water, .matte] where !Self.keeps(model) { await models.unload(model) }
        }
        do {
            let visionResult = try AppleSegmentation.subject(picture.vision, source: source)
            let rule = LowLightRule.decide(picture.metadata, medianLuminance: input.medianLuminance)
            if loadsAhead, visionResult.seed == nil { early.append(Task { try await models.load(.water) }) }
            if loadsAhead, rule.inRule { early.append(Task { try await models.load(.matte) }) }
            let steps = SmartSeed.SubjectModels(
                region: ModelProvenance(try models.identity(of: .subject)), gate: ModelProvenance(try models.identity(of: .water)), matte: ModelProvenance(try models.identity(of: .matte)),
                runRegion: {
                    if let region { return try await region.value }
                    return try await findRegion()
                },
                runGate: { try await models.water(for: input, keepLoaded: Self.keeps(.water)) },
                runMatte: { try await models.matte(seed: $0, on: input, keepLoaded: Self.keeps(.matte)) })
            let result = try await SmartSeed.subject(vision: visionResult, picture: picture.vision, source: source, rule: rule, models: steps)
            await finish()
            return result
        } catch {
            await finish()
            throw error
        }
    }

    private static func keeps(_ model: BundledMaskModel) -> Bool { MaskModels.keptModels.contains(model) }

    private func prepare(stage: @escaping @Sendable (SmartStage) -> Void) async throws {
        guard models.needsPreparation else { return }
        stage(.preparing(0))
        try await models.prepare { progress in stage(.preparing(progress.fraction)) }
        stage(.finding)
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
        try await prepare(stage: stage)
        let models = models
        let gated = loadsAhead ? Task { () -> WaterScore in
            let gate = try AppleSegmentation.waterScore(picture.vision)
            if gate.passes { try? await models.load(.water) }
            return gate
        } : nil
        func finish() async {
            gated?.cancel()
            _ = await gated?.result
            if !Self.keeps(.water) { await models.unload(.water) }
        }
        do {
            let outputs = try await models.sky(for: picture.input)
            let da3 = ModelProvenance(try models.identity(of: .sky))
            let crop = ModelSquare.crop(outputs.sky, planeSide: SkyModelRunner.side, layout: outputs.layout)
            let seed = try SkySeed(skyHead: crop, width: outputs.layout.contentWidth, height: outputs.layout.contentHeight, model: da3,
                                   square: outputs.squareRecipe)
            let gate = if let gated { try await gated.value } else { try AppleSegmentation.waterScore(picture.vision) }
            let result = try await SmartSeed.sky(seed, picture: picture.vision, source: source, gate: gate) {
                stage(.checkingWater)
                let maps = try await models.water(for: picture.input, keepLoaded: Self.keeps(.water))
                let eomt = ModelProvenance(try models.identity(of: .water))
                return try WaterMap(side: EomtModelRunner.mapSide, values: maps.water, square: EomtModelRunner.side,
                                    contentWidth: maps.layout.contentWidth, contentHeight: maps.layout.contentHeight,
                                    originX: maps.layout.originX, originY: maps.layout.originY, model: eomt, mapsSHA256: maps.digest)
            }
            await finish()
            return result
        } catch {
            await finish()
            throw error
        }
    }

    public func warm(stopped: @escaping @Sendable () -> Bool, giveWay: @escaping @Sendable () async -> Void) async {
        let kept = MaskModels.keptModels.filter { (try? models.identity(of: $0)) != nil }
        await giveWay()
        guard !stopped() else { return }
        if models.needsPreparation { _ = try? await models.prepare(stopped: stopped) }
        for model in kept {
            await giveWay()
            guard !stopped() else { return }
            try? await models.load(model)
        }
        await warmVision(stopped: stopped, giveWay: giveWay)
    }

    /// Vision loads a request's own model at the request's first call, whatever the picture.
    private func warmVision(stopped: () -> Bool, giveWay: () async -> Void) async {
        guard !lock.withLock({ visionIsWarm }), let blank = try? Self.blankPicture() else { return }
        let source = SeedSource(sourceSHA256: "", app: app)
        let calls: [() throws -> Void] = [
            { _ = try AppleSegmentation.subject(blank, source: source) },
            { _ = try AppleSegmentation.waterScore(blank) },
            { _ = try AppleSegmentation.person(blank, source: source) },
        ]
        for call in calls {
            await giveWay()
            guard !stopped() else { return }
            try? call()
        }
        lock.withLock { visionIsWarm = true }
    }

    private static func blankPicture() throws -> AppleSegmentation.Picture {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGContext(data: nil, width: 512, height: 341, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage() else {
            throw MaskError.invalid("a blank picture can be made")
        }
        return try AppleSegmentation.Picture(image)
    }

    public func unloadSky() async -> Bool {
        var unloaded = false
        for model in BundledMaskModel.allCases {
            guard await models.isLoaded(model) else { continue }
            await models.unload(model)
            unloaded = true
        }
        return unloaded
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

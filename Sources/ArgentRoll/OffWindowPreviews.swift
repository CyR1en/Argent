import ArgentCore
import CoreGraphics
import Foundation

public enum OffWindowPreviews {
    public static let maximumLongSide = 4096
    public static let maximumWaiting = 2

    public enum Picture: Sendable {
        /// A saved frame can pin an archived revision of the stock at this index.
        case film(stock: Int, settings: DevelopSettings, stockOverride: (stock: Stock, digest: String)? = nil)
        case neutral(lens: LensSettings)

        var lens: LensSettings {
            switch self {
            case .film(_, let settings, _): settings.lens
            case .neutral(let lens): lens
            }
        }
    }

    public struct Cover: Sendable {
        public let maskID: UUID
        public let fractions: CGRect

        public init(maskID: UUID, fractions: CGRect) {
            self.maskID = maskID
            self.fractions = fractions
        }
    }

    public struct Request: Sendable {
        public let frame: Frame
        public let picture: Picture
        public let space: OutputSpace
        public let pixels: Int
        public let printLimits: Bool
        public let cover: Cover?

        public init(frame: Frame, picture: Picture, space: OutputSpace, pixels: Int,
                    printLimits: Bool = false, cover: Cover? = nil) {
            self.frame = frame
            self.picture = picture
            self.space = space
            self.pixels = pixels
            self.printLimits = printLimits
            self.cover = cover
        }
    }

    public struct Work: OptionSet, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }

        public static let decode = Self(rawValue: 1 << 0)
        public static let render = Self(rawValue: 1 << 1)
        public static let cover = Self(rawValue: 1 << 2)
        public static let printLimits = Self(rawValue: 1 << 3)
    }

    public struct Preview: Sendable {
        public let image: CGImage
        public let source: SourceStamp
        public let work: Work
        public let printLimits: PrintLimits?
        public let cover: RegionCoverage?
        // A retained preview can keep a window cache hit alive after eviction.
        let lease: Lane.Lease
    }

    public enum Failure: Error, Equatable {
        case invalidRequest
        case sourceUnavailable
        case sourceChanged
        case developing
        case busy
        case unavailable
    }

    final class Lane: @unchecked Sendable {
        let queue: OperationQueue = {
            let queue = OperationQueue()
            queue.name = "Argent off-window previews"
            queue.qualityOfService = .utility
            queue.maxConcurrentOperationCount = 1
            return queue
        }()

        private let lock = NSLock()
        private var pending = 0
        private var retained = 0
        private var windowWork = 0
        private var developing = false
        private var generation: UInt64 = 0
        private static let maximumRetained = 4

        final class Lease: Sendable {
            private let lane: Lane
            init(lane: Lane) { self.lane = lane }
            deinit { lane.release() }
        }

        func reserve(_ work: Work) throws -> (Lease, UInt64) {
            try lock.withLock {
                if developing && !work.isEmpty { throw Failure.developing }
                guard retained < Self.maximumRetained,
                      work.isEmpty || pending <= maximumWaiting else { throw Failure.busy }
                if !work.isEmpty { pending += 1 }
                retained += 1
                return (Lease(lane: self), generation)
            }
        }

        func finishWork() { lock.withLock { pending -= 1 } }
        private func release() { lock.withLock { retained -= 1 } }

        func setDeveloping(_ value: Bool) {
            lock.withLock {
                if value && !developing { generation &+= 1 }
                developing = value
            }
        }

        func check(_ expected: UInt64) throws {
            try lock.withLock {
                if developing || generation != expected { throw Failure.developing }
            }
        }

        func beginWindowWork() { lock.withLock { windowWork += 1 } }
        func endWindowWork() { lock.withLock { windowWork -= 1 } }
        var hasWindowWork: Bool { lock.withLock { windowWork > 0 } }

        // Window demand and a develop can both take precedence before a miss takes its turn.
        func begin(_ expected: UInt64, turns: DecodeTurns, queuesBusy: () -> Bool) throws -> Bool {
            try lock.withLock {
                guard !developing, generation == expected else { throw Failure.developing }
                guard windowWork == 0, !queuesBusy() else { return false }
                guard turns.beginPreview(stopped: { false }) else { throw Failure.developing }
                return true
            }
        }
    }
}

extension OffWindowPreviews {
    enum Sampling: Sendable {
        case scaled(side: Int, fillsSide: Bool)
        case refined(width: Int, height: Int, tile: Int?)
    }

    // The picture can outlive its decode. Keep the recipe for the scene without pinning its textures.
    final class Scene: @unchecked Sendable {
        private(set) weak var entry: FilmPreviews.LinearEntry?
        let id: UUID
        let decoderVersion: String
        let sampling: Sampling
        let lens: ResolvedLensCorrection?
        let downscaledTo: Int?
        let width: Int
        let height: Int

        init(_ entry: FilmPreviews.LinearEntry) {
            self.entry = entry
            id = entry.id
            decoderVersion = entry.frame.decoderVersion
            sampling = entry.sampling
            lens = entry.frame.lens
            downscaledTo = entry.downscaledTo
            width = entry.frame.width
            height = entry.frame.height
        }
    }

    struct Plan: Sendable {
        let snapshot: FrameHeaders.Snapshot
        var source: SourceStamp { snapshot.source }
        let generation: UInt64
        let route: DecoderRoute
        let stock: Stock?
        let image: CGImage?
        let coverScene: Scene?
        let mask: Mask?
        let coverage: RegionCoverage?
        let probe: DevelopSettings?
        let limits: PrintLimits?

        var work: Work {
            var work: Work = []
            if image == nil { work.formUnion([.decode, .render]) }
            if mask != nil && coverage == nil {
                work.insert(.cover)
                if let coverScene, coverScene.entry == nil { work.insert(.decode) }
            }
            if probe != nil && limits == nil { work.insert(.printLimits) }
            return work
        }
    }

    static func coverKey(scene: UUID, mask: Mask, version: String, fractions: CGRect) -> RenderedImageCache.CoverKey {
        .init(scene: scene, version: version, mask: mask.coverage,
              perPixel: MaskRefiner.perPixelSelection(mask) != nil, fractions: fractions)
    }

    static func coverage(on frame: LinearFrame, fractions: CGRect, values: (MaskRegion) throws -> [UInt8]?) rethrows -> RegionCoverage? {
        guard let region = MaskRegion(frameWidth: frame.width, frameHeight: frame.height,
                                      left: fractions.minX, top: fractions.minY, right: fractions.maxX, bottom: fractions.maxY) else { return nil }
        let placed = region.fractions(frameWidth: frame.width, frameHeight: frame.height)
        guard let values = try values(region) else { return nil }
        return RegionCoverage(values: values, width: region.width, height: region.height,
                                  fractions: CGRect(x: placed.left, y: placed.top, width: placed.width, height: placed.height))
    }

    static func make(_ request: Request, plan: Plan, lease: Lane.Lease,
                     patches: (any RemovalPatchSource)?, seeds: (any MaskSeedProvider)?,
                     check: () throws -> Void) throws -> Preview {
        try check()
        let gpu = try GPU(maxIdlePoolBytes: 0), resize = try AreaResize(gpu: gpu)
        let seeds: (any MaskSeedProvider)? = (seeds as? StoredMaskSeeds).map { StoredMaskSeeds(store: $0.store) } ?? seeds
        let patches: (any RemovalPatchSource)? = (patches as? PatchStore.Cache).map { $0.store.source() } ?? patches
        gpu.maskRefiner.seeds = seeds
        try check()
        var work = plan.work
        let renderer = (work.contains(.render) || work.contains(.printLimits)) ? try plan.stock.map { try FilmRenderer(gpu: gpu, stock: $0) } : nil
        var image = plan.image
        var cover = plan.coverage
        var decoded: LinearFrame?
        if image == nil {
            let decodeSide: Int
            switch request.picture {
            case .film(_, let settings, _):
                decodeSide = FilmPreviews.frameDecodeSide(forPixels: request.pixels, frame: plan.snapshot.frame, geometry: settings.geometry)
            case .neutral:
                decodeSide = request.pixels
            }
            let input = try decode(plan.snapshot.frame, route: plan.route, sampling: .scaled(side: decodeSide, fillsSide: true),
                                   gpu: gpu, resize: resize, check: check)
            try check()
            let lens = LensResolver.resolve(LensFile(reading: plan.snapshot.frame.baseURL), settings: request.picture.lens)
            let scene = try LensStage(gpu: gpu, patches: patches).correct(input, with: lens)
            decoded = scene
            try check()
            let texture: PooledTexture
            // A film's colours come into the space by its frame's mapping, the neutral scene's by the clip.
            let gamut: OutputGamut
            let ownsTexture: Bool
            switch request.picture {
            case .film(_, let settings, _):
                ownsTexture = true // This render is private to the preview.
                gamut = settings.outputGamut
                guard let renderer else { throw Failure.invalidRequest }
                let rendered = try renderer.render(scene, settings: settings, mayHoldGrainStrips: true).image
                if !settings.geometry.isIdentity {
                    try check()
                    let resolved = try ResolvedGeometry(settings.geometry, sourceWidth: rendered.width, sourceHeight: rendered.height,
                                                        clampConstrainedEdges: true)
                    texture = try GeometryStage(gpu: gpu).apply(rendered, resolved: resolved)
                } else {
                    texture = rendered
                }
            case .neutral:
                ownsTexture = false
                gamut = .clip
                texture = scene.image
            }
            try check()
            image = try withExtendedLifetime(texture) {
                try FilmPreviews.displayImage(texture.texture, space: request.space, gamut: gamut, maxPixelSize: request.pixels,
                                              gpu: gpu, resize: resize, context: gpu.ciContext, ownsTexture: ownsTexture)
            }
        }
        if work.contains(.cover), let mask = plan.mask, let requestCover = request.cover,
           case .film(_, let settings, _) = request.picture {
            try check()
            if let source = plan.coverScene {
                if let held = source.entry {
                    decoded = held.frame
                    work.remove(.decode)
                } else {
                    work.insert(.decode)
                    decoded = try? replay(source, frame: plan.snapshot.frame, gpu: gpu, resize: resize, patches: patches, check: check)
                    try check()
                }
            }
            if let decoded {
                cover = try? coverage(on: decoded, fractions: requestCover.fractions) {
                    try gpu.regionCoverage(of: mask, version: settings.manual.adjustments.masks.version, on: decoded, region: $0, seeds: seeds)
                }
            }
        }
        var limits = plan.limits
        if let probe = plan.probe, limits == nil, let renderer {
            try check()
            limits = try? FilmPreviews.probeLimits(renderer: renderer, settings: probe, space: request.space,
                                                   gpu: gpu, resize: resize, context: gpu.ciContext)
        }
        guard let image else { throw Failure.unavailable }
        return Preview(image: image, source: plan.source, work: work, printLimits: limits, cover: cover, lease: lease)
    }

    private static func replay(_ scene: Scene, frame: Frame, gpu: GPU, resize: AreaResize,
                               patches: (any RemovalPatchSource)?, check: () throws -> Void) throws -> LinearFrame? {
        let route = route(for: DecoderChoice.of(decoderVersion: scene.decoderVersion))
        let input = try decode(frame, route: route, sampling: scene.sampling, gpu: gpu, resize: resize, check: check)
        guard input.decoderVersion == scene.decoderVersion, let lens = scene.lens else { return nil }
        try check()
        var staged = try LensStage(gpu: gpu, patches: patches).correct(input, with: lens)
        if let side = scene.downscaledTo {
            try check()
            staged = try FilmPreviews.downscaled(staged, longSide: side, resize: resize)
        }
        return staged.width == scene.width && staged.height == scene.height ? staged : nil
    }

    static func route(for choice: DecoderChoice) -> DecoderRoute {
        switch choice {
        case .apple: .apple
        case .raw9: .raw9
        case .inHouse: .inHouse
        }
    }

    /// The frame's decode through `FrameDecoder`: a raw's as before, a merged frame's members each so decoded and merged.
    private static func decode(_ frame: Frame, route: DecoderRoute, sampling: Sampling,
                               gpu: GPU, resize: AreaResize, check: () throws -> Void) throws -> LinearFrame {
        var options = DecodeOptions()
        options.lensCorrection = false
        let frames = FrameDecoder(gpu: gpu)
        switch sampling {
        case .scaled(let side, let fillsSide):
            options.maxLongSide = side
            options.fillsMaxLongSide = fillsSide
            let decoder = ChosenDecoder(gpu: gpu, choices: DecoderChoices(route: route), contextPerDecode: true)
            decoder.keepsInHouseBuffers = false
            return try frames.decode(frame, with: decoder, options: options, stopped: { (try? check()) == nil })
        case .refined(let width, let height, let tile):
            options.tileSize = tile
            options.appleDecoder = route == .raw9 ? .learned : .classic
            return try frames.decode(frame, with: AppleRawDecoder(gpu: gpu, contextPerDecode: true), options: options,
                                     areaResizedTo: (width, height), using: resize, stopped: { (try? check()) == nil })
        }
    }
}

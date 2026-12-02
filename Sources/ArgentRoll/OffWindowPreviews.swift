import ArgentCore
import CoreGraphics
import Foundation

public enum OffWindowPreviews {
    public static let maximumLongSide = 4096
    public static let maximumWaiting = 2

    public enum Picture: Sendable {
        case film(stock: Int, settings: DevelopSettings)
        case neutral(lens: LensSettings)

        var lens: LensSettings {
            switch self {
            case .film(_, let settings): settings.lens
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

        // The develop transition shares the lock. Only running work enters DecodeTurns.
        func begin(_ expected: UInt64, turns: DecodeTurns) throws {
            try lock.withLock {
                guard !developing, generation == expected else { throw Failure.developing }
                guard turns.beginPreview(stopped: { false }) else { throw Failure.developing }
            }
        }
    }
}

extension OffWindowPreviews {
    struct Plan: Sendable {
        let source: SourceStamp
        let generation: UInt64
        let route: DecoderRoute
        let stock: Stock?
        let image: CGImage?
        let mask: Mask?
        let coverage: RegionCoverage?
        let probe: DevelopSettings?
        let limits: PrintLimits?

        var work: Work {
            var work: Work = []
            if image == nil { work.formUnion([.decode, .render]) }
            if mask != nil && coverage == nil { work.insert(.cover) }
            if probe != nil && limits == nil { work.insert(.printLimits) }
            return work
        }
    }

    static func coverKey(decode: String, pixels: Int, refined: Bool, mask: Mask, version: String,
                         fractions: CGRect) -> RenderedImageCache.CoverKey {
        .init(decode: decode, pixels: pixels, refined: refined, version: version, mask: mask.coverage,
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
        let gpu = try GPU(maxIdlePoolBytes: 0), resize = try AreaResize(gpu: gpu)
        let seeds: (any MaskSeedProvider)? = (seeds as? StoredMaskSeeds).map { StoredMaskSeeds(store: $0.store) } ?? seeds
        let patches: (any RemovalPatchSource)? = (patches as? PatchStore.Cache).map { $0.store.source() } ?? patches
        gpu.maskRefiner.seeds = seeds
        let renderer = try plan.stock.map { try FilmRenderer(gpu: gpu, stock: $0) }
        try check()
        var image = plan.image
        var cover = plan.coverage
        if image == nil {
            let decoder = ChosenDecoder(gpu: gpu, choices: DecoderChoices(route: plan.route), contextPerDecode: true)
            decoder.keepsInHouseBuffers = false
            var options = FilmPreviews.frameDecodeOptions(longSide: request.pixels)
            options.lensCorrection = false
            let input = try decoder.decode(request.frame.url, options: options)
            try check()
            let lens = LensResolver.resolve(LensFile(reading: request.frame.url), settings: request.picture.lens)
            let decoded = try LensStage(gpu: gpu, patches: patches).correct(input, with: lens)
            try check()
            let texture: PooledTexture
            switch request.picture {
            case .film(_, let settings):
                guard let renderer else { throw Failure.invalidRequest }
                texture = try renderer.render(decoded, settings: settings).image
            case .neutral:
                texture = decoded.image
            }
            try check()
            image = try withExtendedLifetime(texture) {
                try FilmPreviews.displayImage(texture.texture, space: request.space, maxPixelSize: request.pixels,
                                              gpu: gpu, resize: resize, context: gpu.ciContext)
            }
            if let mask = plan.mask, let requestCover = request.cover, case .film(_, let settings) = request.picture {
                try check()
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
        return Preview(image: image, source: plan.source, work: plan.work, printLimits: limits, cover: cover, lease: lease)
    }
}

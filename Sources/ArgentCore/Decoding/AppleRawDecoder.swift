import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import Metal

public enum AppleDecoderVersion: String, Sendable, Codable, CaseIterable {
    case classic = "8"
    /// RAW 9: Apple's learned demosaic and denoise, a tiled Core ML network on the Neural Engine
    /// (macOS 27), for the a7 IV's Bayer modes since 2026-10-19 (docs/decoder.md section 18). It
    /// cannot be pinned across macOS or asset updates; on one build it repeats bit for bit.
    case learned = "9"

    var coreImage: CIRAWDecoderVersion { CIRAWDecoderVersion(rawValue: rawValue) }
}

/// A box of a full-size decode, made without the frame round it. Its own type, because a `LinearFrame` smaller than its picture is
/// a scaled decode.
public struct DecodedBox {
    public let texture: MTLTexture
    public let box: RemovalPatch.Box
    public let frameWidth: Int
    public let frameHeight: Int
    public let pins: DecodePins

    public var decoderVersion: String { pins.decoderVersion }
}

/// `DecodeOptions.appleDecoder` picks RAW 8 or RAW 9. A RAW 9 decode works in extended linear
/// sRGB and is converted to the working space as it is written (`GPU.learnedWorkingColorSpace`).
public final class AppleRawDecoder: RawDecoder {
    /// CIE D55, the daylight the Kodak sheets assume. Apple's a7 IV profile reads it back
    /// as 5501 K with tint +10.0. `neutralTemperature` 5500 with tint 0 is not the same
    /// point: that is the Planckian locus, which sits 10 tint units magenta of D55.
    public static let daylightNeutral = DecodePins.Chromaticity(x: 0.33243, y: 0.34744)
    public static let anchorVersion = "1"
    public static let pinnedDecoderVersion = AppleDecoderVersion.classic.rawValue
    public static let learnedDecoderVersion = AppleDecoderVersion.learned.rawValue

    /// Whether a decode at `scale` runs in Core Image's draft mode, its faster demosaic: RAW 8 at half
    /// size and below, where capture sharpening takes back its softness (`CaptureSharpening`). RAW 9
    /// never: draft mode saves it no time (about 0.5 s either way at 960 pixels), and without it a scaled
    /// decode's film keeps 0.87 to 1.06 of its develop's finest band area-resized and its neutral raw
    /// 0.87 to 1.03, against 0.89 to 1.12 with draft mode and the scaling mask and 0.76 to 0.90 (measured
    /// on the lossless sample and the still life from 960 to 4096 pixels, docs/decoder.md section 18).
    public static func draftMode(scale: Float, version: AppleDecoderVersion) -> Bool {
        version == .classic && scale <= 0.5
    }

    public static func offers(_ version: AppleDecoderVersion, _ filter: CIRAWFilter) -> Bool {
        filter.supportedDecoderVersions.contains(version.coreImage)
    }

    public static func dngCalibration(for url: URL) -> DNGColorCalibration? {
        try? DNGColorCalibration(contentsOf: url)
    }

    private let gpu: GPU
    private let previewPreparation: [ARWLayout.Encoding: NSLock] = [
        .uncompressed: NSLock(), .compressed: NSLock(), .losslessBayer: NSLock(),
    ]
    public let contextPerDecode: Bool

    /// `contextPerDecode` gives each decode a Core Image context of its own, freed with it.
    /// Core Image keeps working surfaces in a context for each frame size it has rendered, so
    /// a shared context grew past 3.8 GB over 19 full-size files of mixed modes against 2.2 GB
    /// with a context each, for about 25 ms a frame (measured, docs/M2-shell.md). A develop
    /// wants that, and so do the previews since 2026-10-19: while a shared context that has
    /// rendered a decode lives, a decode in a context of its own on the same GPU in 768-pixel tiles
    /// takes 1.6 times as long with RAW 9 and 3.2 times with RAW 8, and a context each costs the
    /// sheet's small decodes nothing measurable (docs/decoder.md section 18).
    public init(gpu: GPU, contextPerDecode: Bool = false) {
        self.gpu = gpu
        self.contextPerDecode = contextPerDecode
    }

    public func decode(_ url: URL, options: DecodeOptions) throws -> LinearFrame {
        try decode(url, options: options, stopped: { false })
    }

    public func decode(_ url: URL, options: DecodeOptions, stopped: () -> Bool) throws -> LinearFrame {
        try autoreleasepool { try decodeNow(url, options: options, stopped: stopped) }
    }

    /// A box of a frame's full-size RAW 9 decode without the rest, the whole decode's bits. Where RAW 9's tiles fall does not
    /// change its pixels at full size, so a removal's crop waits about 0.1 s in place of 1.5 (measured 2026-12-22). RAW 8's do
    /// change, up to 13 pixels of a box, so its boxes are cut from the whole decode.
    public func decode(_ url: URL, options: DecodeOptions, box: RemovalPatch.Box, stopped: () -> Bool) throws -> DecodedBox {
        try autoreleasepool {
            let prepared = try prepare(url, options: options, stopped: stopped)
            let extent = prepared.extent, pins = prepared.pins
            guard pins.decoderVersion == Self.learnedDecoderVersion, pins.scale == 1, !pins.lensCorrection,
                  extent.size == CGSize(width: prepared.picture.width, height: prepared.picture.height) else {
                throw RemovalError.invalid("a box is decoded alone from RAW 9 at full size")
            }
            // The box counts its rows from the picture's top, Core Image from its bottom.
            let region = CGRect(x: extent.minX + CGFloat(box.x), y: extent.maxY - CGFloat(box.y + box.height),
                                width: CGFloat(box.width), height: CGFloat(box.height))
            guard extent.contains(region) else { throw RemovalError.invalid("a removal's input lies inside the frame") }
            // Not the pool's: boxes seldom repeat a size, and it would keep each.
            let output = try gpu.makeTexture(width: box.width, height: box.height)
            let context = self.context(for: pins)
            for rect in renderTiles(of: region, options: options, pins: pins) {
                guard !stopped() else { throw DecodeError.stopped(url) }
                try render(prepared, rect, with: context, to: output, at: CGPoint(x: rect.minX - region.minX, y: rect.minY - region.minY))
            }
            return DecodedBox(texture: output, box: box, frameWidth: prepared.picture.width, frameHeight: prepared.picture.height, pins: pins)
        }
    }

    public func decode(_ url: URL, options: DecodeOptions, areaResizedTo size: (width: Int, height: Int),
                       using resize: AreaResize, stopped: () -> Bool) throws -> LinearFrame {
        try autoreleasepool {
            let prepared = try prepare(url, options: options, stopped: stopped)
            let extent = prepared.extent, pins = prepared.pins
            let (width, height) = (Int(extent.width), Int(extent.height))
            let output = try gpu.texturePool.acquire(width: size.width, height: size.height)
            let pieces = try resize.pieces(sourceWidth: width, sourceHeight: height, onto: output.texture)
            let context = self.context(for: pins)
            for rect in Self.tiles(of: extent, side: pins.tileSize ?? max(width, height)) {
                guard !stopped() else { throw DecodeError.stopped(url) }
                let piece = try gpu.texturePool.acquire(width: Int(rect.width), height: Int(rect.height))
                try render(prepared, rect, with: context, to: piece.texture, at: .zero)
                // Core Image lays a tile's rows into its own texture as into the frame's, so the
                // tile goes in at its offset in the frame (tested against the whole decode).
                try pieces.add(piece.texture, x: Int(rect.minX - extent.minX), y: Int(rect.minY - extent.minY))
            }
            try pieces.finish()
            return LinearFrame(image: output, decoderVersion: pins.decoderVersion,
                               scale: Float(max(size.width, size.height)) / Float(max(width, height)),
                               pins: pins, readback: prepared.readback, picture: prepared.picture)
        }
    }

    private struct Prepared {
        let filter: CIRAWFilter
        let image: CIImage
        /// The same picture without noise reduction, where the noise stage's ceiling needs repair.
        let plain: CIImage?
        let extent: CGRect
        let pins: DecodePins
        let readback: DecodeReadback
        let picture: MaskSpace
    }

    /// Each render goes through a Core Image task, on the context's own command queue. Rendered into command buffers of
    /// the GPU's one queue, RAW 9 decodes made at once in contexts of their own came back with a tile of RAW 9's network
    /// black or garbled, 49 of 120 at the sheet's size two at once, and none alone, through tasks or with RAW 8; through a
    /// task a decode's pixels are the same to the bit (measured 2026-10-29, docs/decoder.md section 18).
    private func render(_ prepared: Prepared, _ rect: CGRect, with context: CIContext, to output: MTLTexture, at place: CGPoint) throws {
        func start(_ image: CIImage, _ rect: CGRect, to texture: MTLTexture, at place: CGPoint) throws -> CIRenderTask {
            let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: nil)
            destination.colorSpace = gpu.workingColorSpace
            return try context.startTask(toRender: image, from: rect, to: destination, at: place)
        }
        guard let plain = prepared.plain else {
            _ = try start(prepared.image, rect, to: output, at: place).waitUntilCompleted()
            return
        }
        let pins = prepared.pins
        // Core Image's own noise reduction of a scaled decode depends on the tile: up to 1 value in 40 of the samples'
        // moved (measured 2026-12-22). At full size it does not, and there the textures are worth cutting.
        let largest = pins.tileSize ?? Int(max(prepared.extent.width, prepared.extent.height))
        let side = pins.scale < 1 ? largest : min(largest, NoiseCeilingRepair.longestTile)
        let edge = CGFloat(NoiseCeilingRepair.Radii(scale: pins.scale).near)
        let repair = try NoiseCeilingRepair(gpu: gpu)
        // As large for a frame's last tile as for its first, so that the pool keeps one set for them all.
        let workspace = try NoiseCeilingRepair.Workspace(width: Int(min(CGFloat(side) + 2 * edge, prepared.extent.width)),
                                                         height: Int(min(CGFloat(side) + 2 * edge, prepared.extent.height)), pool: gpu.texturePool)
        for tile in Self.tiles(of: rect, side: side) {
            let seen = tile.insetBy(dx: -edge, dy: -edge).intersection(prepared.extent)
            // Both started before either is waited for: Core Image decompresses the raw once for the two. If one fails the other
            // still ends before its texture goes back to the pool.
            let tasks = [(prepared.image, workspace.reduced), (plain, workspace.plain)].map { image, output in
                Result { try start(image, seen, to: output.texture, at: .zero) }
            }
            let ended = tasks.map { task in Result { _ = try task.get().waitUntilCompleted() } }
            for result in ended { try result.get() }
            try repair.apply(workspace, seen: (Int(seen.width), Int(seen.height)),
                             origin: (Int(tile.minX - seen.minX), Int(tile.minY - seen.minY)), size: (Int(tile.width), Int(tile.height)),
                             scale: pins.scale, gain: exp2(pins.exposureGainStops + pins.modeExposureStops), to: output,
                             at: (Int(place.x + tile.minX - rect.minX), Int(place.y + tile.minY - rect.minY)))
        }
    }

    private func context(for pins: DecodePins) -> CIContext {
        let learned = pins.decoderVersion == Self.learnedDecoderVersion
        if contextPerDecode { return learned ? gpu.makeLearnedContext() : gpu.makeContext() }
        return learned ? gpu.learnedContext : gpu.ciContext
    }

    private func prepare(_ url: URL, options: DecodeOptions, stopped: () -> Bool) throws -> Prepared {
        try MergedFrameNeedsMerge.refuse(url)
        let layout = try? ARWLayout.read(from: url)
        if contextPerDecode, options.appleDecoder == .learned, options.maxLongSide != nil,
           !options.fillsMaxLongSide, let encoding = layout?.encoding, let preparation = previewPreparation[encoding] {
            return try preparation.withLock {
                guard !stopped() else { throw DecodeError.stopped(url) }
                return try prepare(url, options: options, layout: layout)
            }
        }
        return try prepare(url, options: options, layout: layout)
    }

    private func prepare(_ url: URL, options: DecodeOptions, layout: ARWLayout?) throws -> Prepared {
        guard let filter = CIRAWFilter(imageURL: url) else { throw DecodeError.unsupportedFile(url) }
        if options.appleDecoder != .classic, !Self.offers(options.appleDecoder, filter) {
            throw DecodeError.versionUnsupported(url, version: options.appleDecoder.rawValue)
        }
        // The raw mode's trim is on the sensor's right and bottom, wherever the file's
        // orientation turns them, so the decode is filled and trimmed as the sensor sees it
        // and turned upright last. Core Image's own turn gives the same pixels (verified).
        let orientation = filter.orientation
        filter.orientation = .up
        // The full-size picture's sensor size, read before `configure` sets a scale: below scale 1 RAW 9 reports another size, and
        // not in proportion (3572 by 2120 for the lossless L sample's 7008 by 4672, measured on macOS 27.2), which would put a mask's
        // field on another aspect in a scaled decode than in the develop's. RAW 7, 8 and 9 report the same at scale 1.
        let native = filter.nativeSize
        let iso = Self.isoSpeed(of: filter)
        var request = options
        var filled: RawMode.FilledPicture?
        if options.fillsMaxLongSide, let longSide = options.maxLongSide, let layout,
           let picture = BodyProfile.named(layout.model)?.mode(for: layout)?.filled(for: layout, longSide: longSide) {
            filled = picture
            request.maxLongSide = nil
            request.scale = picture.scale
        }
        let configured = Self.configure(filter, options: request, iso: iso, layout: layout, sensorSize: native)
        var pins = configured.pins

        func picture(of output: CIImage) -> CIImage {
            let sensorImage = Self.repeatingWholeEdges(of: output, native: native, scale: pins.scale)
            let sensorPicture: CIImage
            if let filled {
                sensorPicture = Self.cut(filled, from: sensorImage)
                pins.trimColumns = Int(sensorImage.extent.integral.width) - filled.width
                pins.trimRows = filled.bottom
            } else {
                var extent = sensorImage.extent.integral
                if pins.trimColumns > 0 || pins.trimRows > 0 {
                    // Core Image puts y = 0 at the bottom of the frame, so dropping the bottom rows
                    // raises the origin.
                    extent = CGRect(x: extent.minX, y: extent.minY + CGFloat(pins.trimRows),
                                    width: extent.width - CGFloat(pins.trimColumns),
                                    height: extent.height - CGFloat(pins.trimRows))
                }
                sensorPicture = sensorImage.cropped(to: extent)
            }
            return sensorPicture.oriented(orientation)
        }
        guard let output = filter.outputImage else { throw DecodeError.noOutput(url) }
        let image = picture(of: output)
        let extent = image.extent.integral
        // A zero extent means the decoder opened the file but could not decode it:
        // a corrupt or unsupported raw, not a bug in the render graph.
        guard Self.hasPixels(extent) else { throw DecodeError.emptyImage(url, nativeSize: filter.nativeSize) }
        var plain: CIImage?
        if pins.repairsNoiseCeiling == true {
            // The one filter gives both pictures: a second would decompress the raw again, 320 ms against 9.
            filter.moireReductionAmount = 0
            filter.luminanceNoiseReductionAmount = 0
            filter.colorNoiseReductionAmount = 0
            guard let output = filter.outputImage else { throw DecodeError.noOutput(url) }
            plain = picture(of: output)
        }
        let fullSize = try Self.fullSizePicture(native: native, orientation: orientation, layout: layout)
        return Prepared(filter: filter, image: image, plain: plain, extent: extent, pins: pins, readback: configured.readback,
                        picture: fullSize)
    }

    static func fullSizePicture(native: CGSize, orientation: CGImagePropertyOrientation, layout: ARWLayout?) throws -> MaskSpace {
        let trim = layout.flatMap { layout in BodyProfile.named(layout.model)?.mode(for: layout)?.trim(for: layout, scale: 1) } ?? (columns: 0, rows: 0)
        let width = Int(native.width.rounded(.up)) - trim.columns, height = Int(native.height.rounded(.up)) - trim.rows
        switch orientation {
        case .left, .leftMirrored, .right, .rightMirrored: return try MaskSpace(width: height, height: width)
        default: return try MaskSpace(width: width, height: height)
        }
    }

    static func hasPixels(_ extent: CGRect) -> Bool {
        guard let width = Int(exactly: extent.width), let height = Int(exactly: extent.height) else { return false }
        return width > 0 && height > 0
    }

    static func tiles(of extent: CGRect, side: Int, strips: Bool = false) -> [CGRect] {
        let edge = CGFloat(side)
        var width = edge, height = edge
        if strips {
            // Full-size RAW 9 spends less time in Core Image when each task spans the short
            // dimension. Keep the square grid's stop opportunities and cap each task at its area.
            let short = min(extent.width, extent.height), long = max(extent.width, extent.height)
            let count = ceil(short / edge) * ceil(long / edge)
            let depth = ceil(long / count)
            if depth * short <= edge * edge, ceil(long / depth) == count {
                (width, height) = extent.width >= extent.height ? (depth, short) : (short, depth)
            }
        }
        var tiles: [CGRect] = []
        var y = extent.minY
        while y < extent.maxY {
            var x = extent.minX
            while x < extent.maxX {
                tiles.append(CGRect(x: x, y: y, width: min(width, extent.maxX - x), height: min(height, extent.maxY - y)))
                x += width
            }
            y += height
        }
        return tiles
    }

    func renderTiles(of extent: CGRect, options: DecodeOptions, pins: DecodePins) -> [CGRect] {
        let side = pins.tileSize ?? max(Int(extent.width), Int(extent.height))
        let strips = contextPerDecode && options.learnedTileSize != nil && options.maxLongSide == nil
            && pins.decoderVersion == Self.learnedDecoderVersion && pins.rawMode != nil && pins.scale == 1 && !pins.lensCorrection
        return Self.tiles(of: extent, side: side, strips: strips)
    }

    private func decodeNow(_ url: URL, options: DecodeOptions, stopped: () -> Bool) throws -> LinearFrame {
        let prepared = try prepare(url, options: options, stopped: stopped)
        let extent = prepared.extent, pins = prepared.pins
        let frameTexture = try gpu.texturePool.acquire(width: Int(extent.width), height: Int(extent.height))
        let context = self.context(for: pins)

        // Tile by tile into the one texture, so the decoder's working surfaces are tile-sized; without a tile
        // size the whole frame is the one tile.
        for rect in renderTiles(of: extent, options: options, pins: pins) {
            guard !stopped() else { throw DecodeError.stopped(url) }
            try render(prepared, rect, with: context, to: frameTexture.texture,
                       at: CGPoint(x: rect.minX - extent.minX, y: rect.minY - extent.minY))
        }

        return LinearFrame(image: frameTexture, decoderVersion: pins.decoderVersion, scale: pins.scale,
                           pins: pins, readback: prepared.readback, picture: prepared.picture)
    }

    /// Core Image rounds a scaled decode's sides up and blends what the picture leaves uncovered of the
    /// last row and column, the sensor's top and right, with black: a7 IV frames keep 0.14 to 0.32 of
    /// that row's light a third covered with RAW 8 and 0.01 to 0.06 with RAW 9 (measured 2026-12-21,
    /// docs/decoder.md section 8). The row or column beside it goes there instead: the size stays the one
    /// the frame view's box and a refined decode are made to, and every other pixel Core Image's, to the
    /// last bit's rounding.
    ///
    /// Moved by a whole pixel, not clamped: Core Image drops a clamp that `cut`'s own follows, and carries
    /// one under RAW 9's resampling (macOS 27.2.1).
    static func repeatingWholeEdges(of image: CIImage, native: CGSize, scale: Float) -> CIImage {
        let extent = image.extent.integral
        guard scale < 1, hasPixels(extent) else { return image }
        func isPartCovered(_ side: CGFloat, of native: CGFloat) -> Bool {
            // The tolerance is `InHouseDecoder.scaledSize`'s: a side the scale makes exact at Float precision is whole.
            side > 1 && side - 1 == (native * CGFloat(scale) + 1e-3).rounded(.down)
        }
        var whole = image
        if isPartCovered(extent.height, of: native.height) {
            whole = whole.transformed(by: CGAffineTransform(translationX: 0, y: 1))
                .cropped(to: CGRect(x: extent.minX, y: extent.maxY - 1, width: extent.width, height: 1)).composited(over: whole)
        }
        if isPartCovered(extent.width, of: native.width) {
            whole = whole.transformed(by: CGAffineTransform(translationX: 1, y: 0))
                .cropped(to: CGRect(x: extent.maxX - 1, y: extent.minY, width: 1, height: extent.height)).composited(over: whole)
        }
        return whole
    }

    /// Core Image cannot place a scaled decode between its own rows: a translation after it
    /// is sampled bilinearly, which cost 9 to 15 percent of the finest detail (measured; docs/M3-auto.md,
    /// section 41).
    static func cut(_ picture: RawMode.FilledPicture, from sensorImage: CIImage) -> CIImage {
        let extent = sensorImage.extent.integral
        let cleanBottom = min(CGFloat(picture.cleanBottom), extent.height - 1)
        let clean = CGRect(x: extent.minX, y: extent.minY + cleanBottom,
                           width: min(extent.width, CGFloat(picture.cleanWidth)), height: extent.height - cleanBottom)
        var image = sensorImage.cropped(to: clean).clampedToExtent()
        if abs(picture.rowPhase) > 0.001 {
            let shift = CIFilter.convolution9Vertical()
            shift.inputImage = image
            shift.weights = rowShiftWeights(picture.rowPhase)
            shift.bias = 0
            image = shift.outputImage ?? image
        }
        return image.cropped(to: CGRect(x: extent.minX, y: extent.minY + CGFloat(picture.bottom),
                                        width: CGFloat(picture.width), height: CGFloat(picture.height)))
    }

    /// Weights for Core Image's nine-row vertical convolution that make each row the image
    /// `phase` pixels above it, Core Image's y being up: Lanczos-3, normalized so a flat field
    /// stays flat. The convolution's first weight is for the row four above (verified,
    /// `AppleRawDecoderTests/rowShiftMovesRowsUp`).
    static func rowShiftWeights(_ phase: Double) -> CIVector {
        func lanczos3(_ x: Double) -> Double {
            guard x != 0 else { return 1 }
            guard abs(x) < 3 else { return 0 }
            let px = Double.pi * x
            return 3 * sin(px) * sin(px / 3) / (px * px)
        }
        let taps = (0..<9).map { lanczos3(Double(4 - $0) - phase) }
        let total = taps.reduce(0, +)
        return CIVector(values: taps.map { CGFloat($0 / total) }, count: 9)
    }

    @discardableResult
    public static func configure(_ filter: CIRAWFilter, options: DecodeOptions, iso: Float?,
                                 layout: ARWLayout? = nil) -> (pins: DecodePins, readback: DecodeReadback) {
        configure(filter, options: options, iso: iso, layout: layout, sensorSize: nil)
    }

    private static func configure(_ filter: CIRAWFilter, options: DecodeOptions, iso: Float?,
                                  layout: ARWLayout?, sensorSize: CGSize?) -> (pins: DecodePins, readback: DecodeReadback) {
        // Apple does not promise the same bits across decoder versions, and a newer macOS
        // can change the default. Version 8 is the default today and covers every a7 IV mode;
        // version 9 covers the Bayer modes (lossless L, uncompressed and lossy compressed).
        if offers(options.appleDecoder, filter) {
            filter.decoderVersion = options.appleDecoder.coreImage
        }
        let learned = filter.decoderVersion.rawValue == learnedDecoderVersion

        let mode = layout.flatMap { BodyProfile.named($0.model)?.mode(for: $0) }
        // Core Image can repeat expensive setup for queries between adjustments.
        // On RAW 8 Bayer, moving the size read changes scaled pixels even with identical pins.
        let groupReads = learned || mode?.encoding == .losslessYCbCr
        let supportsMoire = groupReads ? filter.isMoireReductionSupported : nil
        let supportsDetail = !learned || filter.isDetailSupported
        let supportsColourNoiseReduction = !learned || filter.isColorNoiseReductionSupported
        // On macOS 27.2.1, reading RAW 9 nativeSize incurs the first-use cost of full-size output even for a preview.
        let knownSize = learned ? sensorSize : nil
        let native = groupReads && options.maxLongSide != nil ? knownSize ?? filter.nativeSize : nil

        filter.boostAmount = 0
        filter.boostShadowAmount = 0
        filter.isGamutMappingEnabled = false
        filter.baselineExposure = 0
        filter.shadowBias = 0
        filter.sharpnessAmount = 0
        filter.isHighlightRecoveryEnabled = true

        let asShotTemperature = filter.neutralTemperature
        let asShotTint = filter.neutralTint
        filter.neutralChromaticity = CGPoint(x: daylightNeutral.x, y: daylightNeutral.y)

        // Apple's per-file default is 1.0 up to about ISO 500 and 0.0 from ISO 640 up, so an
        // unpinned roll would demosaic its high-ISO frames differently from the rest. The
        // a7 IV has at most a weak one-direction low-pass filter and colour moire shows on
        // fine fabric, so it stays on everywhere. About 21 ms, 5 percent of a full-size decode.
        // Decoder 9 reports it unsupported.
        var moireReduction: Float?
        if supportsMoire ?? filter.isMoireReductionSupported {
            filter.moireReductionAmount = 1
            moireReduction = 1
        }
        // Both default to 0 today; set so a future default cannot change pixels. RAW 9 offers
        // no detail control, so it is left alone and recorded as absent.
        filter.contrastAmount = 0
        var detail: Float?
        if supportsDetail {
            filter.detailAmount = 0
            detail = filter.detailAmount
        }
        // At boost 0 this amount was measured to have no effect at 0, 1 or 2. It is pinned so
        // a future default cannot change pixels. Highlight headroom comes from highlight
        // recovery, which extends clipped neutrals to about +4.95 EV over 0.18.
        filter.extendedDynamicRangeAmount = 1

        let gainStops = ExposureAnchor.gainStops(iso: iso)
        let modeStops = mode?.exposureStops ?? 0
        filter.exposure = gainStops + modeStops
        let scale = options.maxLongSide.map { maxLongSide -> Float in
            let size = native ?? filter.nativeSize
            let longSide = Float(max(size.width, size.height))
            return longSide > 0 ? min(1, Float(maxLongSide) / longSide) : options.scale
        } ?? options.scale
        let trim = layout.flatMap { layout in mode?.trim(for: layout, scale: scale) } ?? (columns: 0, rows: 0)
        filter.scaleFactor = scale
        filter.isDraftModeEnabled = draftMode(scale: scale, version: learned ? .learned : .classic)
        filter.isLensCorrectionEnabled = options.lensCorrection
        let luminance = learned
            ? options.learnedLuminanceNoiseReduction ?? NoiseReduction.learnedLuminanceAmount(iso: iso)
            : options.luminanceNoiseReduction ?? NoiseReduction.luminanceAmount(iso: iso)
        filter.luminanceNoiseReductionAmount = luminance
        // RAW 9's network removes colour noise itself and offers no control: not set, recorded absent.
        var colour: Float?
        if supportsColourNoiseReduction {
            filter.colorNoiseReductionAmount = options.colorNoiseReduction
            colour = filter.colorNoiseReductionAmount
        }

        let pins = DecodePins(
            version: DecodePins.currentVersion,
            decoderVersion: filter.decoderVersion.rawValue,
            baselineExposure: filter.baselineExposure,
            shadowBias: filter.shadowBias,
            sharpness: filter.sharpnessAmount,
            boost: filter.boostAmount,
            boostShadow: filter.boostShadowAmount,
            gamutMapping: filter.isGamutMappingEnabled,
            highlightRecovery: filter.isHighlightRecoveryEnabled,
            extendedDynamicRange: filter.extendedDynamicRangeAmount,
            neutralChromaticity: daylightNeutral,
            moireReduction: moireReduction,
            contrast: filter.contrastAmount,
            detail: detail,
            anchorDecodedMidTone: ExposureAnchor.decodedMidTone,
            anchorVersion: anchorVersion,
            exposureGainStops: gainStops,
            luminanceNoiseReduction: luminance,
            colorNoiseReduction: colour,
            lensCorrection: filter.isLensCorrectionEnabled,
            scale: filter.scaleFactor,
            draftMode: filter.isDraftModeEnabled,
            rawMode: mode?.name,
            modeExposureStops: modeStops,
            trimColumns: trim.columns,
            trimRows: trim.rows,
            tileSize: learned ? options.learnedTileSize ?? options.tileSize : options.tileSize,
            repairsNoiseCeiling: mode?.encoding == .losslessYCbCr
                && ((moireReduction ?? 0) > 0 || luminance > 0 || (colour ?? 0) > 0) ? true : nil)
        let readback = DecodeReadback(
            asShotTemperature: asShotTemperature, asShotTint: asShotTint,
            neutralTemperature: filter.neutralTemperature, neutralTint: filter.neutralTint)
        return (pins, readback)
    }

    public static func readback(of url: URL) -> DecodeReadback? {
        autoreleasepool {
            guard let filter = CIRAWFilter(imageURL: url) else { return nil }
            if offers(.classic, filter) { filter.decoderVersion = AppleDecoderVersion.classic.coreImage }
            let asShotTemperature = filter.neutralTemperature, asShotTint = filter.neutralTint
            filter.neutralChromaticity = CGPoint(x: daylightNeutral.x, y: daylightNeutral.y)
            return DecodeReadback(asShotTemperature: asShotTemperature, asShotTint: asShotTint,
                                  neutralTemperature: filter.neutralTemperature, neutralTint: filter.neutralTint)
        }
    }

    public static func isoSpeed(of filter: CIRAWFilter) -> Float? {
        guard let exif = filter.properties[kCGImagePropertyExifDictionary as String] as? [String: Any] else { return nil }
        return isoSpeed(exif: exif)
    }

    /// `ISOSpeedRatings` is an Exif SHORT and saturates at 65535 (measured on ISO 102400
    /// and 204800 files), so `RecommendedExposureIndex`, a LONG, is preferred whenever the
    /// ratings are absent or saturated. A saturated rating with nothing better is still
    /// returned: it says the ISO is at least that, which is what the noise tiers need.
    public static func isoSpeed(exif: [String: Any]) -> Float? {
        let ratings = (exif[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.floatValue
        let recommended = (exif[kCGImagePropertyExifRecommendedExposureIndex as String] as? NSNumber)?.floatValue
        if let ratings, ratings != 65535 { return ratings }
        return recommended ?? ratings
    }
}

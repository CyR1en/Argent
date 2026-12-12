import CoreGraphics
import Foundation
import Metal
import simd

/// What auto development measures in a frame, once, from the contact sheet's scene-linear
/// decode, so the sheet, the frame view and the develop print it the same way.
///
/// `meanStops` is where the frame's light sits against a metered mid-gray, in scene-referred
/// stops at the Negative LUT's input (the spec defines every auto bound in those stops): the
/// weighted, trimmed mean of log2 luminance minus log2(0.18). A lab prints the frame so that
/// level lands where a metered gray card would, within bounds; see `AutoPrint`.
public struct ExposureAnalysis: Sendable, Equatable, Codable {
    /// Changes when the measurement changes, so a recipe or a cache knows its value is stale.
    /// 2026-10-06-6: Vision sees the frame upright, and face boxes are from the top left.
    /// 2026-10-06-7: the gray gamut's floor at -1.3 stops, and every mid-tone estimating the light
    /// when none is inside it (docs/M3-auto.md, section 12).
    /// 2026-10-07-1: each sample is its cell's mean light, not one pixel, and the decoder's lift
    /// of dark noise is taken out for a body whose noise is known (docs/M3-auto.md, section 16).
    /// 2026-10-07-2: each face carries its skin's colour (`FaceMeasure.skin`).
    /// 2026-10-07-3: lossless M and S decode 0.06 and 0.02 stops darker (decode pins 2026-10-07-1),
    /// so a frame of theirs measured before reads that much bright; the other modes measure as before.
    /// 2026-10-07-4: the a7 IV's shot noise is the published conversion gain, 0.243 at ISO 100
    /// against 0.355, so less of a high-ISO dark frame's light is taken for the decoder's lift
    /// (`BodyNoise`; docs/research/noise-and-hardware.md).
    /// 2026-10-09-1: a face's level uses the mean log luminance of the same retained, unclipped
    /// skin cells as its colour, with the whole-inset level retained when skin is unavailable.
    /// 2026-10-18-1: the measurement is unchanged, and Auto aims each frame by `FittedPlacement`,
    /// fitted on FiveK's experts (docs/M3-auto.md section 42), so a roll measured before is printed
    /// again with the new aim.
    /// 2026-10-19-1: the measurement is unchanged, and `FittedPlacement` is refitted on 1,092 FiveK
    /// photos with the face's error weighted twice, full face weight from 0.25 % of the frame and that
    /// weight on the frame's level too (docs/M3-auto.md section 43), so a roll is printed again.
    /// 2026-10-19-2: the a7 IV's lossless L, uncompressed and compressed frames are measured from
    /// Apple's RAW 9 decode, which RAW 8 or the in-house decoder made before (docs/decoder.md
    /// section 18), so each is measured again. RAW 9 denoises before any clip and lifts a dark frame
    /// little and not as RAW 8 does, so nothing is taken out of its decodes (`DecodedNoise.appleDecode`).
    /// 2026-10-29-1: the measurement is unchanged, but until 2026-10-29 a RAW 9 sheet decode made beside
    /// another could lose a tile, and a frame was measured from it (docs/decoder.md section 18, "Damaged
    /// tiles from two decodes at once"), so by the owner's decision each frame is measured again from a
    /// whole decode.
    /// 2026-11-05-1: the measurement is unchanged, and Auto's aim is fitted to Lightroom's Auto with a
    /// tone step beside it (docs/research/auto/balance-research.md, section 7c), so a roll is printed again.
    public static let currentVersion = "2026-12-05-2"
    /// The histogram's bins: half a stop each from five stops under mid-gray, where the level
    /// floors its light (`ExposureAnalyzer.floorStops`), to five over, so light the negative no
    /// longer records cannot tell two frames of one scene apart (docs/provenance.md).
    public static let histogramLowStops: Float = -5
    public static let histogramBinStops: Float = 0.5
    public static let histogramBins = 20

    public var version: String
    public var meanStops: Float
    /// The share of the frame's finite cells' centre weight that took part, after clipped pixels
    /// were set aside and before the trim.
    public var validWeight: Float
    /// The centre-weighted distribution of log2 luminance against mid-gray over `histogramBins`
    /// half-stop bins, including clipped light, for telling one scene from the next when the
    /// roll is smoothed. The bins sum to 1 if any cell holds finite light. The histogram is
    /// empty when no cell holds finite light.
    public var histogram: [Float]
    /// The camera's own white balance for the frame, in kelvin, from the decoder's read-back:
    /// a change of light between frames shows here even though the decode ignores it.
    public var asShotTemperature: Float?
    public var sceneEV100: Float?
    /// The scene's light per channel by shades of gray, the L6 mean of each channel over the
    /// frame's mid-tones with clipped pixels left out, in log2 stops against mid-gray, red,
    /// green, blue; empty when no mid-tones were found. Its colour is the cast auto lab
    /// balance corrects (`AutoBalance`).
    public var grayEstimate: [Float]
    /// The faces Vision found, metered (`FaceMeter`).
    public var faces: [FaceMeasure]

    public init(version: String = ExposureAnalysis.currentVersion, meanStops: Float, validWeight: Float,
                histogram: [Float] = [], asShotTemperature: Float? = nil, sceneEV100: Float? = nil,
                grayEstimate: [Float] = [], faces: [FaceMeasure] = []) {
        self.grayEstimate = grayEstimate
        self.faces = faces
        self.version = version
        self.meanStops = meanStops
        self.validWeight = validWeight
        self.histogram = histogram
        self.asShotTemperature = asShotTemperature
        self.sceneEV100 = sceneEV100
    }

    /// The earth mover's distance between two frames' histograms, in stops: how far the
    /// light of one would have to move to look like the other's. `nil` if either is missing.
    public func histogramDistance(to other: ExposureAnalysis) -> Float? {
        guard histogram.count == Self.histogramBins, other.histogram.count == Self.histogramBins else { return nil }
        var cumulative: Float = 0, distance: Float = 0
        for (a, b) in zip(histogram, other.histogram) {
            cumulative += a - b
            distance += abs(cumulative)
        }
        return distance * Self.histogramBinStops
    }

    public var isCurrent: Bool { version == Self.currentVersion }

    private enum CodingKeys: String, CodingKey {
        case version, meanStops, validWeight, histogram, asShotTemperature, sceneEV100, grayEstimate, faces
    }

    /// Reads what an older build wrote, too: its fields are missing, its version says it is
    /// stale, and the recipe around it still opens.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(String.self, forKey: .version)
        meanStops = try c.decode(Float.self, forKey: .meanStops)
        validWeight = try c.decodeIfPresent(Float.self, forKey: .validWeight) ?? 0
        histogram = try c.decodeIfPresent([Float].self, forKey: .histogram) ?? []
        asShotTemperature = try c.decodeIfPresent(Float.self, forKey: .asShotTemperature)
        sceneEV100 = try c.decodeIfPresent(Float.self, forKey: .sceneEV100)
        grayEstimate = try c.decodeIfPresent([Float].self, forKey: .grayEstimate) ?? []
        faces = try c.decodeIfPresent([FaceMeasure].self, forKey: .faces) ?? []
    }

    /// The faces' share of the frame.
    public var faceArea: Float { faces.reduce(0) { $0 + $1.area } }

    /// The faces' level, weighted by their size; `nil` without faces.
    public var faceLevelStops: Float? {
        let area = faceArea
        guard area > 0 else { return nil }
        return faces.reduce(0) { $0 + $1.levelStops * $1.area } / area
    }
}

/// The chromaticities a gray surface can show under some plausible light, through the decode's
/// fixed D55 neutral: red against blue from `redBlue.lowerBound` (a clear sky's shade) to
/// `redBlue.upperBound` (tungsten and candlelight) stops, and green against magenta within
/// `greenMagenta` stops either way. Shades of gray over these pixels alone leaves out the
/// strongly coloured surfaces that fool it (measured, docs/M3-auto.md sections 3 and 12).
public struct GrayGamut: Sendable, Equatable {
    public var redBlue: ClosedRange<Float>
    public var greenMagenta: Float
    public var followsLocus: Bool

    public init(redBlue: ClosedRange<Float>, greenMagenta: Float, followsLocus: Bool = false) {
        self.redBlue = redBlue
        self.greenMagenta = greenMagenta
        self.followsLocus = followsLocus
    }

    public static func locusGreenMagenta(redBlue: Float) -> Float {
        redBlue >= 0 ? 0.178 * redBlue : 0.24 * redBlue
    }

    /// -1.3 stops of red against blue, which holds all but the coolest percent of the lights
    /// measured on Cube++'s gray cubes (docs/M3-auto.md section 12), to +2.1, about 2,700 K
    /// (CIE 1931, computed through the pin); and a fluorescent's green.
    public static let plausibleLight = GrayGamut(redBlue: -1.3...2.7, greenMagenta: 0.35, followsLocus: true)

    public func contains(_ rgb: SIMD3<Float>) -> Bool {
        contains(logRed: log2(rgb.x), logGreen: log2(rgb.y), logBlue: log2(rgb.z))
    }

    /// `contains` of the light whose channels' log2 are given, so a caller that has them takes no log twice.
    @inline(__always)
    func contains(logRed r: Float, logGreen g: Float, logBlue b: Float) -> Bool {
        let rb = r - b
        let center = followsLocus ? Self.locusGreenMagenta(redBlue: rb) : 0
        return redBlue.contains(rb) && abs(g - (r + b) / 2 - center) <= greenMagenta
    }

    public static func containsDeepWarm(_ rgb: SIMD3<Float>) -> Bool {
        containsDeepWarm(logRed: log2(rgb.x), logGreen: log2(rgb.y), logBlue: log2(rgb.z))
    }

    /// `containsDeepWarm` of the light whose channels' log2 are given.
    @inline(__always)
    static func containsDeepWarm(logRed r: Float, logGreen g: Float, logBlue b: Float) -> Bool {
        let rb = r - b
        guard (-1.3...4.3).contains(rb) else { return false }
        let gm = g - (r + b) / 2
        if rb <= 2.7 {
            return abs(gm - locusGreenMagenta(redBlue: rb)) <= 0.35
        }
        return abs(gm - 0.19 * rb) <= 0.28
    }
}

/// Measures `ExposureAnalysis` from a scene-linear frame on the CPU.
///
/// Constants from the M3 research (docs/M3-research.md, section 2), each an inference from
/// photofinishing patents and Apple's, then measured on the corpus (docs/M3-auto.md, section 1):
/// - centre-weighted rings of 1.0, 0.5 and 0.25 out to the corners;
/// - the darkest 2 percent and the brightest 7 percent of the weight dropped;
/// - clipped pixels left out: those within 3 percent of the frame's brightest channel value,
///   when that value is past `clipFloorStops`, where the decoder can have clipped;
/// - light under five stops below mid-gray counted as five stops under, where the negative's toe
///   stops responding: on the six stocks' datasheet curves each layer's gradient falls under a
///   tenth of its mid-gray value between 4.5 and 6.2 stops under the metered gray, median 4.9
///   (computed; docs/provenance.md), so sensor noise in a dark scene does not move the level.
///
/// Each sample of the grid is the mean light of its cell, the `step` by `step` block of pixels
/// around it, not the one pixel at its centre (since 2026-10-07): a log taken of one noisy or
/// textured pixel reads low, so the level and the gray estimate moved with the decode's noise and
/// its size. With cells, the sheet's 960-pixel decode measures what cells of a full-size decode do
/// (docs/M3-auto.md, section 16). Given the decoder's noise (`DecodedNoise`), each cell's light is
/// then taken back from what the decoder's clip of dark noise made of it.
///
/// The research also proposed leaving out saturated pixels. On Cube++'s 1,597 scenes (CC BY 4.0)
/// it sets aside up to all of a frame's weight, a sixth of the frames cross a fallback at half, and
/// it moves levels by up to 1.6 stops (measured; docs/provenance.md), so it was dropped.
public enum ExposureAnalyzer {
    public static let darkTrim: Float = 0.02
    public static let brightTrim: Float = 0.07
    /// The fewest analysis samples on the long side; the 960-pixel preview is sampled every
    /// few pixels.
    public static let samplesOnLongSide = 240

    /// The decoder clips neutral light at +4.9 stops over mid-gray in lossless L and +3.56 and
    /// +3.55 in lossless M and S after their corrections (docs/research/camera.md); nothing under
    /// this can be a clip.
    public static let clipFloorStops: Float = 3.5
    /// Light below this, in stops against mid-gray, counts as this.
    public static let floorStops: Float = -5

    /// How the analysis reads the frame at each sample of its grid.
    public enum Sampling: Sendable {
        /// The one pixel at the sample's place, as the analysis read until 2026-10-07; kept for
        /// measuring the change.
        case points
        /// The mean light of the sample's cell.
        case cells
    }

    /// The analysis grid of a frame: one sample per `step` by `step` cell, rows from the
    /// picture's bottom as the frame's texture runs.
    public struct Grid: Sendable {
        public var width: Int
        public var height: Int
        public var step: Int
        public var frameWidth: Int
        public var frameHeight: Int
        /// Each cell's mean light over its pixels that are not clipped, RGB; zero when all are.
        public var light: [SIMD3<Float>]
        /// Each cell's mean light over all its finite pixels.
        public var all: [SIMD3<Float>]
        /// The share of each cell's finite pixels that are not clipped.
        public var unclipped: [Float]
        /// Each cell's centre weight: rings of 1, 0.5 and 0.25 by the elliptical radius of its
        /// sample, 1 at the middle of each edge. A cell without finite light has weight zero.
        public var weight: [Float]

        /// The pixel at the middle of cell `index`, column and row.
        public func centre(_ index: Int) -> (x: Int, y: Int) {
            (index % width * step + step / 2, index / width * step + step / 2)
        }
    }

    /// Analyses `frame`, a scene-linear decode in the working space; with `workingSpace` it
    /// also looks for faces. With `info`, the raw's header, the decoder's lift of dark noise is
    /// taken out for a body whose noise is known (`DecodedNoise.appleDecode`).
    public static func analyze(_ frame: LinearFrame, workingSpace: CGColorSpace? = nil, info: ARWFrameInfo? = nil) -> ExposureAnalysis {
        measure(frame, workingSpace: workingSpace, info: info).analysis
    }

    /// Analyses `frame` as `analyze` does, and describes it for matching frames of a sequence from
    /// the same grid (`SequenceDescriptor`). `clipFloorStops` is where the frame's brightest light
    /// can be a clip: a merged frame's is higher than a raw's (`FrameDecoder.clipFloorStops(of:)`).
    public static func measure(_ frame: LinearFrame, workingSpace: CGColorSpace? = nil,
                               info: ARWFrameInfo? = nil,
                               clipFloorStops: Float = ExposureAnalyzer.clipFloorStops) -> (analysis: ExposureAnalysis, descriptor: SequenceDescriptor) {
        let noise = info.flatMap { DecodedNoise.appleDecode(model: $0.model, iso: $0.iso, pins: frame.pins) }
        // The analysis' histogram and the descriptor's detail take the same log of each cell's light.
        let (grid, stops) = gridAndStops(texture: frame.texture, noise: noise, clipFloorStops: clipFloorStops,
                                         pool: frame.image.pool)
        var analysis = analyze(grid: grid, allStops: stops)
        analysis.asShotTemperature = frame.readback?.asShotTemperature
        analysis.sceneEV100 = info?.sceneEV100.map(Float.init)
        if let workingSpace {
            let faces = FaceMeter.detections(frame.texture, workingSpace: workingSpace)
            analysis.faces = FaceMeter.meter(faces, grid: grid)
        }
        return (analysis, SequenceDescriptor(grid: grid, noise: noise, stops: stops))
    }

    /// Analyses `texture`, an `rgba16Float` frame in the working space.
    public static func analyze(_ texture: MTLTexture) -> ExposureAnalysis {
        analyze(pixels: pixels(of: texture), width: texture.width, height: texture.height)
    }

    /// The texture's RGBA half floats, row by row.
    public static func pixels(of texture: MTLTexture) -> [Float16] {
        let width = texture.width, height = texture.height
        let count = width * height * 4
        guard count > 0 else { return [] }
        // The read writes every element, so the array is not cleared first.
        return [Float16](unsafeUninitializedCapacity: count) { buffer, initialized in
            read(texture, into: UnsafeMutableRawPointer(buffer.baseAddress!))
            initialized = count
        }
    }

    /// Reads `texture`, `rgba16Float`, into `target` row by row, in bands of rows at once: the texture's
    /// layout is undone on the CPU, so the read is the measurement's longest step when one thread makes it.
    /// A band starts on a multiple of 32 rows, the texture's blocks: a read that starts inside a block
    /// can take ten times as long as the whole frame read by one thread.
    static func read(_ texture: MTLTexture, into target: UnsafeMutableRawPointer) {
        let width = texture.width, height = texture.height
        guard width > 0, height > 0 else { return }
        let blocks = (height + 31) / 32
        let bands = min(blocks, 16, 2 * processors, (width * height + 65_535) / 65_536)
        let destination = UncheckedRaw(pointer: target)
        let source = UncheckedTexture(texture: texture)
        forEachBand(blocks, bands: bands) { _, range in
            let top = range.lowerBound * 32, bottom = min(height, range.upperBound * 32)
            source.texture.getBytes(destination.pointer + top * width * 8, bytesPerRow: width * 8,
                                    from: MTLRegionMake2D(0, top, width, bottom - top), mipmapLevel: 0)
        }
    }

    /// Analyses `pixels`, RGBA half floats in the working space, row by row.
    public static func analyze(pixels: [Float16], width: Int, height: Int,
                               floorStops: Float = ExposureAnalyzer.floorStops,
                               grayGamut: GrayGamut? = .plausibleLight,
                               grayGamutFallback: Bool = true,
                               sampling: Sampling = .cells, noise: DecodedNoise? = nil) -> ExposureAnalysis {
        analyze(grid: grid(pixels: pixels, width: width, height: height, sampling: sampling, noise: noise),
                floorStops: floorStops, grayGamut: grayGamut, grayGamutFallback: grayGamutFallback)
    }

    /// The analysis grid of `pixels`, RGBA half floats in the working space, row by row: each
    /// cell's light read as `sampling` says, and with `noise` taken back from the decoder's lift.
    /// Light at the brightest past `clipFloorStops` over mid-gray is taken as clipped.
    public static func grid(pixels: [Float16], width: Int, height: Int, sampling: Sampling = .cells,
                            noise: DecodedNoise? = nil,
                            clipFloorStops: Float = ExposureAnalyzer.clipFloorStops) -> Grid {
        let layout = GridLayout(width: width, height: height)
        guard sampling == .cells, layout.count > 0 else {
            return pointGrid(pixels: pixels, layout: layout, sampling: sampling, noise: noise, clipFloorStops: clipFloorStops)
        }
        let framed = width * height * 4
        precondition(pixels.count >= framed, "\(pixels.count) half floats for a frame of \(width) by \(height)")
        // Light the array holds past the frame's pixels still counts towards the brightest, as it always has.
        var beyond: Float = 0
        for index in stride(from: framed, to: pixels.count, by: 4) {
            let v = SIMD3(Float(pixels[index]), Float(pixels[index + 1]), Float(pixels[index + 2]))
            if v.x.isFinite && v.y.isFinite && v.z.isFinite { beyond = max(beyond, v.max()) }
        }
        return pixels.withUnsafeBufferPointer { buffer in
            cellGrid(layout, pixels: UnsafeRawPointer(buffer.baseAddress!), noise: noise,
                     clipFloorStops: clipFloorStops, brightestBeyond: beyond)
        }
    }

    /// The analysis grid of `texture`, an `rgba16Float` frame in the working space, as `grid(pixels:)`
    /// makes it of the texture's `pixels(of:)`.
    static func grid(texture: MTLTexture, noise: DecodedNoise? = nil,
                     clipFloorStops: Float = ExposureAnalyzer.clipFloorStops) -> Grid {
        gridAndStops(texture: texture, noise: noise, clipFloorStops: clipFloorStops).grid
    }

    /// `grid(texture:)` and its `luminanceStops`, taken as the grid is made.
    static func gridAndStops(texture: MTLTexture, noise: DecodedNoise?, clipFloorStops: Float,
                             pool: TexturePool? = nil) -> (grid: Grid, stops: [Float]) {
        let width = texture.width, height = texture.height
        let layout = GridLayout(width: width, height: height)
        guard layout.count > 0 else {
            let grid = grid(pixels: pixels(of: texture), width: width, height: height, noise: noise, clipFloorStops: clipFloorStops)
            return (grid, luminanceStops(grid))
        }
        return TexturePool.withReadback(pool: pool, bytes: width * height * 8) { storage in
            read(texture, into: storage)
            var grid: Grid?
            let stops = [Float](unsafeUninitializedCapacity: layout.count) { buffer, initialized in
                grid = cellGrid(layout, pixels: UnsafeRawPointer(storage), noise: noise, clipFloorStops: clipFloorStops,
                                brightestBeyond: 0, stops: buffer.baseAddress!)
                initialized = layout.count
            }
            return (grid!, stops)
        }
    }

    /// The grid's shape for a frame of `width` by `height`: one sample a `step` by `step` cell.
    struct GridLayout {
        let width: Int, height: Int, step: Int, columns: Int, rows: Int
        var count: Int { columns * rows }

        init(width: Int, height: Int) {
            self.width = width
            self.height = height
            step = max(1, max(width, height) / samplesOnLongSide)
            // The samples sit at step / 2 and every step after, as many as fit, and one at least on a
            // side narrower than half a step.
            columns = width < 1 ? 0 : max(1, width > step / 2 ? (width - step / 2 + step - 1) / step : 0)
            rows = height < 1 ? 0 : max(1, height > step / 2 ? (height - step / 2 + step - 1) / step : 0)
        }

        /// Cell `column`, `row`'s centre weight: rings of 1, 0.5 and 0.25 by the elliptical radius of its sample.
        @inline(__always)
        func ringWeight(column: Int, row: Int) -> Float {
            let cx = Float(width - 1) / 2, cy = Float(height - 1) / 2
            let x = min(column * step + step / 2, width - 1), y = min(row * step + step / 2, height - 1)
            let dx = (Float(x) - cx) / max(cx, 1), dy = (Float(y) - cy) / max(cy, 1)
            let radius = (dx * dx + dy * dy).squareRoot()
            return radius < 1.0 / 3 ? 1 : radius < 2.0 / 3 ? 0.5 : 0.25
        }
    }

    static let processors = max(1, ProcessInfo.processInfo.activeProcessorCount)

    /// Runs `body` over `count` items in `bands` contiguous ranges, at once when there are several.
    @inline(__always)
    static func forEachBand(_ count: Int, bands: Int, _ body: @Sendable (Int, Range<Int>) -> Void) {
        guard bands > 1 else {
            if count > 0 { body(0, 0..<count) }
            return
        }
        DispatchQueue.concurrentPerform(iterations: bands) { band in
            let lower = band * count / bands, upper = (band + 1) * count / bands
            if lower < upper { body(band, lower..<upper) }
        }
    }

    /// Bands for a pass over `cells` cells, one only for a small grid.
    static func cellBands(_ cells: Int) -> Int { min(2 * processors, max(1, cells / 2_048)) }

    /// A cell's pixels, each RGBA half floats at 8 bytes, `rowBytes` apart.
    @inline(__always)
    private static func pixel(_ base: UnsafeRawPointer, _ offset: Int) -> SIMD4<Float> {
        // Lane by lane: the vector conversion asks the OS version at every call, and takes twice as long.
        let h = base.load(fromByteOffset: offset, as: SIMD4<Float16>.self)
        return SIMD4<Float>(Float(h.x), Float(h.y), Float(h.z), Float(h.w))
    }

    /// Iterate within this cell in row order so the sums round the same. Previews
    /// at 960 and 1440 pixels have four and six pixels per cell row. Fixed bounds
    /// let the compiler unroll these loops. All offsets stay in the RGBA16F frame.
    @inline(__always)
    private static func cellChannels(_ pixels: UnsafeRawPointer, rowBytes: Int, xs: Range<Int>, ys: Range<Int>)
        -> (SIMD4<Float>, SIMD4<Float>) {
        var sum = SIMD4<Float>.zero, peak = SIMD4<Float>.zero
        @inline(__always)
        func add(_ offset: Int) {
            let v = pixel(pixels, offset)
            sum += v
            peak = simd_max(peak, v)
        }

        var start = ys.lowerBound &* rowBytes &+ xs.lowerBound &* 8
        switch xs.count {
        case 1:
            for _ in ys {
                add(start)
                start &+= rowBytes
            }
        case 4:
            for _ in ys {
                for i in 0..<4 { add(start &+ i &* 8) }
                start &+= rowBytes
            }
        case 6:
            for _ in ys {
                for i in 0..<6 { add(start &+ i &* 8) }
                start &+= rowBytes
            }
        default:
            for _ in ys {
                var offset = start
                let end = start &+ xs.count &* 8
                while offset <= end &- 16 {
                    add(offset)
                    add(offset &+ 8)
                    offset &+= 16
                }
                if offset < end { add(offset) }
                start &+= rowBytes
            }
        }
        return (sum, peak)
    }

    /// Revisit a cell that contains nonfinite RGB or clipped light, skipping whole pixels.
    @inline(__always)
    private static func filteredCell(_ pixels: UnsafeRawPointer, rowBytes: Int, xs: Range<Int>, ys: Range<Int>,
                                     clip: Float) -> (sum: SIMD4<Float>, count: Int32, brightest: Float) {
        var sum = SIMD4<Float>.zero, count: Int32 = 0, brightest: Float = 0
        for y in ys {
            for x in xs {
                let v = pixel(pixels, y * rowBytes + x * 8)
                guard v.x.isFinite && v.y.isFinite && v.z.isFinite else { continue }
                let peak = max(max(v.x, v.y), v.z)
                guard peak < clip else { continue }
                sum += v
                count &+= 1
                brightest = max(brightest, peak)
            }
        }
        return (sum, count, brightest)
    }

    /// The grid of `layout`'s cells over `pixels`, the frame's RGBA half floats row by row, each cell's
    /// light the mean of its pixels. `brightestBeyond` is the brightest finite light the caller's array
    /// holds past the frame. With `stops`, each cell's `luminanceStops` too, written there.
    ///
    /// The same sums as one pass that adds a cell's pixels in rows from its first: the bands of cell
    /// rows are summed at once and each cell initially keeps all its finite light. Once the frame's
    /// clip is known, the maximum for each band and cell tells us which cells to revisit.
    private static func cellGrid(_ layout: GridLayout, pixels: UnsafeRawPointer, noise: DecodedNoise?,
                                 clipFloorStops: Float, brightestBeyond: Float,
                                 stops: UnsafeMutablePointer<Float>? = nil) -> Grid {
        let width = layout.width, height = layout.height, step = layout.step
        let columns = layout.columns, rows = layout.rows, count = layout.count
        let rowBytes = width * 8
        let counts = UnsafeMutablePointer<Int32>.allocate(capacity: count)
        let maxima = UnsafeMutablePointer<Float>.allocate(capacity: count)
        let bands = min(rows, max(1, min(2 * processors, width * height / 32_768)))
        let bandBrightest = UnsafeMutablePointer<Float>.allocate(capacity: bands)
        defer { counts.deallocate(); maxima.deallocate(); bandBrightest.deallocate() }
        let covered = min(columns * step, width)
        let stopsFloor = 0.18 * exp2(ExposureAnalyzer.floorStops)

        var allCells: [SIMD3<Float>] = [], unclippedCells: [Float] = [], weights: [Float] = []
        let lightCells = [SIMD3<Float>](unsafeUninitializedCapacity: count) { light, lightCount in
            allCells = [SIMD3<Float>](unsafeUninitializedCapacity: count) { all, allCount in
                unclippedCells = [Float](unsafeUninitializedCapacity: count) { unclipped, unclippedCount in
                    weights = [Float](unsafeUninitializedCapacity: count) { weight, weightCount in
                        let out = CellOutput(light: light.baseAddress!, all: all.baseAddress!,
                                             unclipped: unclipped.baseAddress!, weight: weight.baseAddress!)
                        let work = CellWork(pixels: pixels, counts: counts, maxima: maxima, bandBrightest: bandBrightest,
                                            stops: stops)
                        // Each cell's finite light, how many pixels hold it and the brightest of them, the cell
                        // finished as though it kept all of it; and the brightest of the pixels in the band's
                        // rows that no cell holds.
                        forEachBand(rows, bands: bands) { band, cellRows in
                            let pixels = work.pixels
                            var bandPeak: Float = 0
                            for row in cellRows {
                                let y0 = row * step, y1 = min(y0 + step, height)
                                for column in 0..<columns {
                                    let x0 = column * step, x1 = min(x0 + step, width)
                                    // Add pixels in row order, keeping a maximum per channel. Any nonfinite RGB
                                    // makes its channel's sum nonfinite, so only those cells need per-pixel tests.
                                    // Alpha never participates in the test or the peak.
                                    let (total, peak) = cellChannels(pixels, rowBytes: rowBytes, xs: x0..<x1, ys: y0..<y1)
                                    var sum = total
                                    let n: Int32, brightest: Float
                                    if sum.x.isFinite && sum.y.isFinite && sum.z.isFinite {
                                        n = Int32((x1 - x0) * (y1 - y0))
                                        brightest = max(max(peak.x, peak.y), peak.z)
                                    } else {
                                        (sum, n, brightest) = filteredCell(pixels, rowBytes: rowBytes, xs: x0..<x1,
                                                                          ys: y0..<y1, clip: .infinity)
                                    }
                                    bandPeak = max(bandPeak, brightest)
                                    let index = row * columns + column
                                    work.counts[index] = n; work.maxima[index] = brightest
                                    var cellAll = n > 0 ? SIMD3(sum.x, sum.y, sum.z) / Float(n) : .zero
                                    if let noise, n > 0 { cellAll = noise.unlifted(cellAll) }
                                    out.weight[index] = n > 0 ? layout.ringWeight(column: column, row: row) : 0
                                    out.light[index] = cellAll
                                    out.all[index] = cellAll
                                    out.unclipped[index] = n > 0 ? 1 : 0
                                    work.stops?[index] = log2(max((cellAll * Rec2020.luma).sum(), stopsFloor))
                                }
                                if covered < width {
                                    for y in y0..<y1 {
                                        for x in covered..<width {
                                            let v = pixel(pixels, y * rowBytes + x * 8)
                                            if v.x.isFinite && v.y.isFinite && v.z.isFinite { bandPeak = max(bandPeak, max(max(v.x, v.y), v.z)) }
                                        }
                                    }
                                }
                            }
                            work.bandBrightest[band] = bandPeak
                        }
                        var brightest = brightestBeyond
                        for band in 0..<bands { brightest = max(brightest, bandBrightest[band]) }
                        for y in min(rows * step, height)..<height {
                            for x in 0..<width {
                                let v = pixel(pixels, y * rowBytes + x * 8)
                                if v.x.isFinite && v.y.isFinite && v.z.isFinite { brightest = max(brightest, max(max(v.x, v.y), v.z)) }
                            }
                        }
                        // A frame whose brightest light could not have clipped keeps all of it.
                        if brightest >= 0.18 * exp2(clipFloorStops) {
                            let clip = brightest * 0.97
                            forEachBand(rows, bands: bands) { band, cellRows in
                                guard work.bandBrightest[band] >= clip else { return }
                                for row in cellRows {
                                    let y0 = row * step, y1 = min(y0 + step, height)
                                    for column in 0..<columns {
                                        let index = row * columns + column
                                        guard work.maxima[index] >= clip else { continue }
                                        let x0 = column * step, x1 = min(x0 + step, width)
                                        let (kept, k, _) = filteredCell(work.pixels, rowBytes: rowBytes, xs: x0..<x1,
                                                                        ys: y0..<y1, clip: clip)
                                        var cellLight = k > 0 ? SIMD3(kept.x, kept.y, kept.z) / Float(k) : .zero
                                        if let noise, k > 0 { cellLight = noise.unlifted(cellLight) }
                                        out.light[index] = cellLight
                                        out.unclipped[index] = Float(k) / max(Float(work.counts[index]), 1)
                                    }
                                }
                            }
                        }
                        weightCount = count
                    }
                    unclippedCount = count
                }
                allCount = count
            }
            lightCount = count
        }
        return Grid(width: columns, height: rows, step: step, frameWidth: width, frameHeight: height,
                    light: lightCells, all: allCells, unclipped: unclippedCells, weight: weights)
    }

    /// The grid as the analysis read it until 2026-10-07, one pixel a cell (`Sampling.points`), and
    /// the grid of a frame with no pixels.
    private static func pointGrid(pixels: [Float16], layout: GridLayout, sampling: Sampling, noise: DecodedNoise?,
                                  clipFloorStops: Float) -> Grid {
        let width = layout.width, height = layout.height, step = layout.step
        // Only pixels with finite RGB contribute to a cell's light and exposure weight.
        func finite(_ v: SIMD3<Float>) -> Bool { v.x.isFinite && v.y.isFinite && v.z.isFinite }
        var brightest: Float = 0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let v = SIMD3(Float(pixels[index]), Float(pixels[index + 1]), Float(pixels[index + 2]))
            if finite(v) { brightest = max(brightest, v.max()) }
        }
        // A frame whose brightest light could not have clipped keeps all of it.
        let clip = brightest >= 0.18 * exp2(clipFloorStops) ? brightest * 0.97 : .infinity
        let columns = layout.columns, rows = layout.rows
        var grid = Grid(width: columns, height: rows, step: step, frameWidth: width, frameHeight: height,
                        light: [], all: [], unclipped: [], weight: [])
        let count = columns * rows
        grid.light.reserveCapacity(count); grid.all.reserveCapacity(count)
        grid.unclipped.reserveCapacity(count); grid.weight.reserveCapacity(count)
        func rgb(_ x: Int, _ y: Int) -> SIMD3<Float> {
            let i = (y * width + x) * 4
            return SIMD3(Float(pixels[i]), Float(pixels[i + 1]), Float(pixels[i + 2]))
        }
        for row in 0..<rows {
            for column in 0..<columns {
                let x = min(column * step + step / 2, width - 1), y = min(row * step + step / 2, height - 1)
                var all = SIMD3<Float>(repeating: 0), kept = SIMD3<Float>(repeating: 0), n: Float = 0, k: Float = 0
                switch sampling {
                case .points:
                    let v = rgb(x, y)
                    if finite(v) {
                        all = v; n = 1
                        if v.max() < clip { kept = v; k = 1 }
                    }
                case .cells:
                    for yy in (row * step)..<min(row * step + step, height) {
                        for xx in (column * step)..<min(column * step + step, width) {
                            let v = rgb(xx, yy)
                            guard finite(v) else { continue }
                            all += v; n += 1
                            if v.max() < clip { kept += v; k += 1 }
                        }
                    }
                }
                var light = k > 0 ? kept / k : SIMD3<Float>(repeating: 0)
                grid.weight.append(n > 0 ? layout.ringWeight(column: column, row: row) : 0)
                n = max(n, 1)
                all /= n
                if let noise {
                    if k > 0 { light = noise.unlifted(light) }
                    all = noise.unlifted(all)
                }
                grid.light.append(light)
                grid.all.append(all)
                grid.unclipped.append(k / n)
            }
        }
        return grid
    }

    /// Each cell's log2 luminance over all its finite pixels, floored at `floorStops` under mid-gray:
    /// the histogram's light and the descriptor's detail (`SequenceDescriptor`).
    static func luminanceStops(_ grid: Grid, floorStops: Float = ExposureAnalyzer.floorStops) -> [Float] {
        let floor = 0.18 * exp2(floorStops)
        let count = grid.all.count
        guard count > 0 else { return [] }
        return grid.all.withUnsafeBufferPointer { all in
            [Float](unsafeUninitializedCapacity: count) { out, initialized in
                let io = UncheckedCells(all: all.baseAddress!, stops: out.baseAddress!)
                forEachBand(count, bands: cellBands(count)) { _, cells in
                    for i in cells { io.stops[i] = log2(max((io.all[i] * Rec2020.luma).sum(), floor)) }
                }
                initialized = count
            }
        }
    }

    /// Analyses a frame's grid.
    public static func analyze(grid: Grid, floorStops: Float = ExposureAnalyzer.floorStops,
                               grayGamut: GrayGamut? = .plausibleLight,
                               grayGamutFallback: Bool = true) -> ExposureAnalysis {
        analyze(grid: grid, allStops: nil, floorStops: floorStops, grayGamut: grayGamut, grayGamutFallback: grayGamutFallback)
    }

    /// A cell's level and its weight in the trimmed mean.
    struct LevelSample { var value: Float; var weight: Float }

    /// Analyses a frame's grid, given `allStops`, its `luminanceStops`, when the caller has them.
    ///
    /// The cells' logs are taken at once, band by band, and everything summed over them is summed in
    /// the cells' order, one by one, so the measurement has the bits of a pass that takes each cell in turn.
    static func analyze(grid: Grid, allStops: [Float]?, floorStops: Float = ExposureAnalyzer.floorStops,
                        grayGamut: GrayGamut? = .plausibleLight,
                        grayGamutFallback: Bool = true) -> ExposureAnalysis {
        let count = grid.light.count
        precondition(grid.weight.count >= count && grid.all.count >= count && grid.unclipped.count >= count,
                     "a grid's cells hold a weight, light and a share each")
        let floor = 0.18 * exp2(floorStops)
        let lowest = 0.18 * exp2(ExposureAnalysis.histogramLowStops)
        // The descriptor's stops are floored where the histogram is, so the histogram takes them.
        let shared = allStops.flatMap { $0.count >= count && ExposureAnalysis.histogramLowStops == ExposureAnalyzer.floorStops ? $0 : nil }
        let midLow: Float = 0.18 * exp2(-4), midHigh: Float = 0.18 * exp2(3)
        let darkFloor = min(midLow, 0.18 * exp2(floorStops))
        let bands = cellBands(count)
        let useDeepWarm = grayGamut == .plausibleLight && grayGamutFallback
        let logMidGray = log2(0.18 as Double)
        let isCandidate: UInt8 = 1, inGamut: UInt8 = 2, inDeepWarm: UInt8 = 4
        let needsGamutLogs = grayGamut != nil || useDeepWarm

        // Each weighed cell's light in stops for the histogram, and the level and luminance of what it keeps;
        // and the mid-tone cells, from the darkest floor either pass of the gray estimate reads: each one's
        // log light against mid-gray, its area, the root of its luminance, and whether it lies in the gray
        // gamut and the deep warm one.
        let capacity = max(count, 1)
        let histogramLog = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        let levels = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        let luminances = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        let candidates = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        let logLight = UnsafeMutablePointer<SIMD3<Double>>.allocate(capacity: capacity)
        let areas = UnsafeMutablePointer<Double>.allocate(capacity: capacity)
        let roots = UnsafeMutablePointer<Double>.allocate(capacity: capacity)
        defer {
            histogramLog.deallocate(); levels.deallocate(); luminances.deallocate()
            candidates.deallocate(); logLight.deallocate(); areas.deallocate(); roots.deallocate()
        }
        grid.light.withUnsafeBufferPointer { light in
            grid.all.withUnsafeBufferPointer { all in
                grid.weight.withUnsafeBufferPointer { weight in
                    grid.unclipped.withUnsafeBufferPointer { unclipped in
                        (shared ?? []).withUnsafeBufferPointer { stops in
                            let cells = AnalysisCells(light: light.baseAddress, all: all.baseAddress, weight: weight.baseAddress,
                                                      unclipped: unclipped.baseAddress, stops: shared == nil ? nil : stops.baseAddress,
                                                      histogramLog: histogramLog, levels: levels, luminances: luminances,
                                                      candidates: candidates, logLight: logLight, areas: areas, roots: roots)
                            forEachBand(count, bands: bands) { _, range in
                                for i in range {
                                    cells.candidates[i] = 0
                                    let cellWeight = cells.weight![i]
                                    guard cellWeight > 0 else { continue }
                                    cells.histogramLog[i] = cells.stops.map { $0[i] }
                                        ?? log2(max((cells.all![i] * Rec2020.luma).sum(), lowest))
                                    let share = cells.unclipped![i]
                                    guard share > 0 else { continue }
                                    let rgb = cells.light![i]
                                    let luminance = (rgb * Rec2020.luma).sum()
                                    cells.luminances[i] = luminance
                                    cells.levels[i] = log2(max(luminance, floor))
                                    guard luminance > darkFloor && luminance < midHigh && rgb.min() > 0 else { continue }
                                    cells.areas[i] = Double(cellWeight * share)
                                    // The luminance weight, area times the root of the luminance held to the
                                    // bright cap, needs the cap the sorted levels give: its root is taken now.
                                    cells.roots[i] = Double(luminance).squareRoot()
                                    cells.logLight[i] = SIMD3<Double>(log2(Double(rgb.x)) - logMidGray,
                                                                      log2(Double(rgb.y)) - logMidGray,
                                                                      log2(Double(rgb.z)) - logMidGray)
                                    var flags = isCandidate
                                    if needsGamutLogs {
                                        let r = log2(rgb.x), g = log2(rgb.y), b = log2(rgb.z)
                                        if grayGamut?.contains(logRed: r, logGreen: g, logBlue: b) ?? true { flags |= inGamut }
                                        if useDeepWarm && GrayGamut.containsDeepWarm(logRed: r, logGreen: g, logBlue: b) { flags |= inDeepWarm }
                                    } else {
                                        flags |= inGamut
                                    }
                                    cells.candidates[i] = flags
                                }
                            }
                        }
                    }
                }
            }
        }

        var histogram = [Float](repeating: 0, count: ExposureAnalysis.histogramBins)
        var totalWeight: Float = 0
        var used = histogram.withUnsafeMutableBufferPointer { bins in
            grid.weight.withUnsafeBufferPointer { weights in
                grid.unclipped.withUnsafeBufferPointer { shares in
                    [LevelSample](unsafeUninitializedCapacity: count) { samples, initialized in
                        var n = 0
                        for index in 0..<count {
                            let weight = weights[index]
                            guard weight > 0 else { continue }
                            totalWeight += weight
                            let stops = histogramLog[index] - log2(0.18)
                            let bin = stops.isFinite ? Int((stops - ExposureAnalysis.histogramLowStops) / ExposureAnalysis.histogramBinStops)
                                : ExposureAnalysis.histogramBins - 1
                            bins[min(max(bin, 0), ExposureAnalysis.histogramBins - 1)] += weight
                            let share = shares[index]
                            guard share > 0 else { continue }
                            (samples.baseAddress! + n).initialize(to: LevelSample(value: levels[index], weight: weight * share))
                            n += 1
                        }
                        initialized = n
                    }
                }
            }
        }
        let hasSamples = !used.isEmpty
        // A frame clipped everywhere is measured from all its finite light.
        if !hasSamples {
            used = zip(grid.all, grid.weight).compactMap { rgb, weight in
                guard weight > 0 else { return nil }
                return LevelSample(value: log2(max((rgb * Rec2020.luma).sum(), floor)), weight: 1)
            }
        }
        let usedWeight = used.reduce(0) { $0 + $1.weight }
        guard usedWeight > 0 else { return ExposureAnalysis(meanStops: 0, validWeight: 0) }

        sortByLevel(&used)
        let lower = usedWeight * darkTrim, upper = usedWeight * (1 - brightTrim)
        var cumulative: Float = 0, sum: Float = 0, kept: Float = 0
        let midLowLog2 = log2(midLow)
        var litWeight: Float = 0
        for sample in used {
            // The part of this sample's weight that lies between the two trims.
            let start = max(cumulative, lower), end = min(cumulative + sample.weight, upper)
            if end > start {
                sum += sample.value * (end - start)
                kept += end - start
            }
            cumulative += sample.weight
            if sample.value > midLowLog2 { litWeight += sample.weight }
        }
        let mean = kept > 0 ? sum / kept : used[used.count / 2].value
        let histogramTotal = histogram.reduce(0, +)
        let capTarget = (litWeight > 0 ? litWeight : usedWeight) * 0.90
        var capCumulative: Float = 0
        var capLog2 = used[used.count - 1].value
        for sample in used where litWeight == 0 || sample.value > midLowLog2 {
            capCumulative += sample.weight
            if capCumulative >= capTarget {
                capLog2 = sample.value
                break
            }
        }
        let brightCap = min(midHigh, exp2(capLog2))
        // A candidate's luminance lies below midHigh and is finite, so its luminance held to the cap,
        // min(luminance, brightCap), is the cap exactly where the cap is the lower.
        let capRoot = Double(brightCap).squareRoot()

        func accumulate(low: Float) -> (gamutSum: SIMD3<Double>, gamutLum: Double, gamutArea: Double,
                                        deepSum: SIMD3<Double>, deepLum: Double, deepArea: Double,
                                        allSum: SIMD3<Double>, allLum: Double, allArea: Double) {
            var gamutSum = SIMD3<Double>(repeating: 0), gamutLum: Double = 0, gamutArea: Double = 0
            var deepSum = SIMD3<Double>(repeating: 0), deepLum: Double = 0, deepArea: Double = 0
            var allSum = SIMD3<Double>(repeating: 0), allLum: Double = 0, allArea: Double = 0
            for index in 0..<count {
                // A luminance is written only for a weighed cell with unclipped light (above), and only such a cell is a
                // candidate, so it is read once the flags say the cell is one.
                let flags = candidates[index]
                guard flags != 0 else { continue }
                let luminance = luminances[index]
                guard luminance > low else { continue }
                let area = areas[index], logRGB = logLight[index]
                let lumWeight = area * (brightCap < luminance ? capRoot : roots[index])
                allSum += logRGB * lumWeight
                allLum += lumWeight
                allArea += area
                if flags & inGamut != 0 {
                    gamutSum += logRGB * lumWeight
                    gamutLum += lumWeight
                    gamutArea += area
                }
                if flags & inDeepWarm != 0 {
                    deepSum += logRGB * lumWeight
                    deepLum += lumWeight
                    deepArea += area
                }
            }
            return (gamutSum, gamutLum, gamutArea, deepSum, deepLum, deepArea, allSum, allLum, allArea)
        }
        var acc = accumulate(low: midLow)
        if hasSamples && darkFloor < midLow && acc.allArea < 0.15 * Double(usedWeight) {
            let extended = accumulate(low: darkFloor)
            if extended.allArea > acc.allArea { acc = extended }
        }
        var gray: [Float] = []
        if acc.gamutLum > 0 {
            var estimate = acc.gamutSum / acc.gamutLum
            if useDeepWarm && acc.deepLum > 0 && acc.deepArea > 1.5 * acc.gamutArea && acc.allArea > 0 {
                let share = acc.gamutArea / acc.allArea
                let t = min(max((0.20 - share) / (0.20 - 0.10), 0), 1)
                let blend = t * t * (3 - 2 * t)
                if blend > 0 {
                    let deep = acc.deepSum / acc.deepLum
                    estimate += (deep - estimate) * blend
                }
            }
            gray = [Float(estimate.x), Float(estimate.y), Float(estimate.z)]
        } else if grayGamutFallback && acc.allLum > 0 {
            let estimate = useDeepWarm && acc.deepLum > 0 ? acc.deepSum / acc.deepLum : acc.allSum / acc.allLum
            gray = [Float(estimate.x), Float(estimate.y), Float(estimate.z)]
        }
        if !gray.allSatisfy(\.isFinite) { gray = [] }
        return ExposureAnalysis(meanStops: mean - log2(0.18), validWeight: hasSamples ? usedWeight / totalWeight : 0,
                                histogram: histogramTotal > 0 ? histogram.map { $0 / histogramTotal } : histogram,
                                grayEstimate: gray)
    }

    /// Sorts `samples` by level as the standard library's sort by `<` does, which keeps equal levels in
    /// their order: an LSD radix sort of the levels' bits, which is stable, and -0 taken as +0 as `<`
    /// takes it. Levels that are not a number, which `<` does not order, take the standard sort.
    static func sortByLevel(_ samples: inout [LevelSample]) {
        let n = samples.count
        guard n >= 256 else {
            samples.sort { $0.value < $1.value }
            return
        }
        // The key is cheap to recover from the sample. Scattering just the samples saves two
        // arrays of keys and keeps each pass to a single stream of writes.
        @inline(__always)
        func levelKey(_ value: Float) -> UInt32 {
            let bits = value == 0 ? UInt32.zero : value.bitPattern
            return bits & 0x8000_0000 != 0 ? ~bits : bits | 0x8000_0000
        }
        let digitBits = 11, buckets = 1 << digitBits, passes = 3
        let histograms = UnsafeMutablePointer<Int>.allocate(capacity: passes * buckets)
        defer { histograms.deallocate() }
        histograms.initialize(repeating: 0, count: passes * buckets)
        var ordered = true
        var varyingBits: UInt32 = 0
        let orderable = samples.withUnsafeBufferPointer { source -> Bool in
            var previous = levelKey(source[0].value)
            for i in 0..<n {
                let value = source[i].value
                if value.isNaN { return false }
                let key = levelKey(value)
                if key < previous { ordered = false }
                varyingBits |= key ^ previous
                previous = key
                for pass in 0..<passes {
                    histograms[pass * buckets + Int((key >> UInt32(pass * digitBits)) & UInt32(buckets - 1))] += 1
                }
            }
            return true
        }
        guard orderable else {
            samples.sort { $0.value < $1.value }
            return
        }
        guard !ordered else { return }
        // An unordered input has at least one varying digit. Its first scatter fills every slot.
        var inSamples = true
        let scratch = [LevelSample](unsafeUninitializedCapacity: n) { b, initialized in
            samples.withUnsafeMutableBufferPointer { a in
                var source = a.baseAddress!, target = b.baseAddress!
                for pass in 0..<passes {
                    let shift = UInt32(pass * digitBits), mask = UInt32(buckets - 1)
                    if (varyingBits >> shift) & mask == 0 { continue }
                    let counts = histograms + pass * buckets
                    var offset = 0
                    for bucket in 0..<buckets {
                        let c = counts[bucket]
                        counts[bucket] = offset
                        offset += c
                    }
                    for i in 0..<n {
                        let sample = source[i]
                        let bucket = Int((levelKey(sample.value) >> shift) & mask)
                        let at = counts[bucket]
                        counts[bucket] = at + 1
                        target[at] = sample
                    }
                    swap(&source, &target)
                    inSamples.toggle()
                }
            }
            initialized = n
        }
        if !inSamples { samples = scratch }
    }
}

/// The pointers a band of the grid's passes reads and writes; each band writes only its own cells.
private struct CellWork: @unchecked Sendable {
    let pixels: UnsafeRawPointer
    let counts: UnsafeMutablePointer<Int32>
    let maxima: UnsafeMutablePointer<Float>
    let bandBrightest: UnsafeMutablePointer<Float>
    let stops: UnsafeMutablePointer<Float>?
}

private struct CellOutput: @unchecked Sendable {
    let light: UnsafeMutablePointer<SIMD3<Float>>
    let all: UnsafeMutablePointer<SIMD3<Float>>
    let unclipped: UnsafeMutablePointer<Float>
    let weight: UnsafeMutablePointer<Float>
}

private struct UncheckedRaw: @unchecked Sendable {
    let pointer: UnsafeMutableRawPointer
}

private struct UncheckedTexture: @unchecked Sendable {
    let texture: MTLTexture
}

private struct UncheckedCells: @unchecked Sendable {
    let all: UnsafePointer<SIMD3<Float>>
    let stops: UnsafeMutablePointer<Float>
}

private struct AnalysisCells: @unchecked Sendable {
    let light: UnsafePointer<SIMD3<Float>>?
    let all: UnsafePointer<SIMD3<Float>>?
    let weight: UnsafePointer<Float>?
    let unclipped: UnsafePointer<Float>?
    let stops: UnsafePointer<Float>?
    let histogramLog: UnsafeMutablePointer<Float>
    let levels: UnsafeMutablePointer<Float>
    let luminances: UnsafeMutablePointer<Float>
    let candidates: UnsafeMutablePointer<UInt8>
    let logLight: UnsafeMutablePointer<SIMD3<Double>>
    let areas: UnsafeMutablePointer<Double>
    let roots: UnsafeMutablePointer<Double>
}

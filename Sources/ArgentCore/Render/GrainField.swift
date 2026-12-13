import Foundation
import Metal

/// The grain noise the print pass reads: two tiles of unit-variance noise, one per layer in red,
/// green and blue, shaped to the dye clouds' power spectrum at an output's pixel pitch.
///
/// Each layer is white Gaussian noise blurred by the two cloud Gaussians (`GrainModel
/// .cloudSigmasMicrometres`) integrated over the pixel, wrapped at the tile's edge so it tiles
/// without a seam, made on the GPU (on the CPU it took 0.1 to 0.3 s a pitch in a release
/// build and up to 27 s in a debug one, measured). The print pass adds the two tiles at offsets from the frame's seed; their
/// sides, 1024 and 1021, share no factor, so the sum repeats only every 1,045,504 pixels. A
/// develop's tiles are made once per pitch, within 5 percent; below a quarter-pixel cloud the noise
/// is white, which all those pitches share. A picture smaller than its develop gets tiles of its
/// own, shaped like the develop's grain area-resized to it (`tiles(longSide:developLongSide:)`).
/// The last few tile pairs made are kept.
public final class GrainField: @unchecked Sendable {
    public static let sides = (1024, 1021)
    private static let kept = 4
    private static let pitchStep: Float = 1.05

    private struct Pipelines {
        let noise: MTLComputePipelineState
        let blur: MTLComputePipelineState
        let combine: MTLComputePipelineState
    }

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let lock = NSLock()
    private var pipelines: Pipelines?
    private var tiles: [(key: Key, a: MTLTexture, b: MTLTexture, scale: Float)] = []

    /// What a tile pair holds.
    private enum Key: Hashable {
        /// A develop's: its pitch in 5 percent steps, 0 for white noise.
        case pitch(Int, silver: Bool)
        /// A smaller picture's: its develop's long side and its own.
        case resized(from: Int, to: Int, silver: Bool)
    }

    public init(device: MTLDevice, queue: MTLCommandQueue) {
        self.device = device
        self.queue = queue
    }

    /// Builds the tile kernels from `library`. Called where renderers are built, on one thread,
    /// since the shader library compiles lazily and is not thread-safe.
    public func prepare(library: MTLLibrary) throws {
        try lock.withLock {
            guard pipelines == nil else { return }
            func pipeline(_ name: String) throws -> MTLComputePipelineState {
                guard let function = library.makeFunction(name: name) else { throw GPUError.shaderFunctionMissing(name) }
                return try device.makeComputePipelineState(function: function)
            }
            pipelines = Pipelines(noise: try pipeline("grain_noise"), blur: try pipeline("grain_blur"),
                                  combine: try pipeline("grain_combine"))
        }
    }

    /// The two tiles for an output whose long side is `longSide` pixels, drawn at its own pitch: a
    /// develop's.
    public func tiles(longSide: Int) throws -> (MTLTexture, MTLTexture) {
        try tiles(longSide: longSide, silver: false)
    }

    private func tiles(longSide: Int, silver: Bool) throws -> (MTLTexture, MTLTexture) {
        let key = Self.bucket(longSide: longSide, silver: silver)
        let found = try tiles(for: .pitch(key, silver: silver)) { (Self.developKernels(bucket: key, silver: silver), 1) }
        return (found.a, found.b)
    }

    /// The tiles, and the grain's scale on the stock's sigma, for a picture `longSide` pixels long that
    /// stands for a develop `developLongSide` long. At the develop's size, or within a pixel of it, they are
    /// the develop's own at r(p). A smaller picture's noise has the statistics of the develop's grain
    /// area-resized to it (`GrainModel.resized`), so the picture and the develop resized to it carry the
    /// same grain (docs/manual-development-validation.md, "Grain tolerance, 2026-10-16").
    public func tiles(longSide: Int, developLongSide: Int, silver: Bool = false) throws -> (a: MTLTexture, b: MTLTexture, scale: Float) {
        guard developLongSide > longSide + 1 else {
            let (a, b) = try tiles(longSide: longSide, silver: silver)
            return (a, b, GrainModel.pixelRatio(longSide: longSide))
        }
        return try tiles(for: .resized(from: developLongSide, to: longSide, silver: silver)) {
            let develop = Self.developKernels(bucket: Self.bucket(longSide: developLongSide, silver: silver), silver: silver)
            let resized = GrainModel.resized(kernels: develop, from: developLongSide, to: longSide)
            return (resized.kernels, GrainModel.pixelRatio(longSide: developLongSide) * resized.sigma)
        }
    }

    /// The pitch of an output `longSide` pixels long in 5 percent steps; 0, white noise, below a
    /// quarter-pixel cloud.
    static func bucket(longSide: Int, silver: Bool = false) -> Int {
        let pitch = GrainModel.pitchMicrometres(longSide: longSide)
        let sigmas = cloudSigmas(silver: silver).map { $0 / pitch }
        return sigmas.max()! < 0.25 ? 0 : Int((log(pitch) / log(Self.pitchStep)).rounded())
    }

    /// A develop's kernels for a bucket: each cloud integrated over a pixel at the bucket's canonical pitch,
    /// so every request in a bucket gets the same grain, whatever frame came first.
    static func developKernels(bucket: Int, silver: Bool = false) -> [[Float]] {
        let bucketPitch = pow(Self.pitchStep, Float(bucket))
        return cloudSigmas(silver: silver).map { bucket == 0 ? kernel(sigma: 0) : kernel(sigma: $0 / bucketPitch) }
    }

    private static func cloudSigmas(silver: Bool) -> [Float] {
        silver ? [4.5, 9] : GrainModel.cloudSigmasMicrometres
    }

    /// The pair kept for `key`, or one made from `spec`'s kernels and kept with its scale.
    private func tiles(for key: Key, spec: () -> (kernels: [[Float]], scale: Float)) throws -> (a: MTLTexture, b: MTLTexture, scale: Float) {
        try lock.withLock {
            if let index = tiles.firstIndex(where: { $0.key == key }) {
                let found = tiles.remove(at: index)
                tiles.append(found)
                return (found.a, found.b, found.scale)
            }
            guard let pipelines else { throw GPUError.shaderFunctionMissing("grain_noise (GrainField.prepare was not called)") }
            let made = spec()
            let a = try texture(side: Self.sides.0, kernels: made.kernels, seed: 0x5eed_0001, pipelines: pipelines)
            let b = try texture(side: Self.sides.1, kernels: made.kernels, seed: 0x5eed_0002, pipelines: pipelines)
            tiles.append((key, a, b, made.scale))
            if tiles.count > Self.kept { tiles.removeFirst() }
            return (a, b, made.scale)
        }
    }

    /// How many tile pairs are kept now.
    var keptCount: Int { lock.withLock { tiles.count } }

    private func makeTexture(side: Int, format: MTLPixelFormat, usage: MTLTextureUsage) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: side, height: side, mipmapped: false)
        descriptor.usage = usage
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw GPUError.textureAllocation }
        return texture
    }

    /// One tile: per cloud size, a field of white noise blurred across and down by that cloud's kernel;
    /// the fields summed and scaled to unit variance from the kernels' weights.
    private func texture(side: Int, kernels: [[Float]], seed: UInt32, pipelines: Pipelines) throws -> MTLTexture {
        let work: MTLTextureUsage = [.shaderRead, .shaderWrite]
        let output = try makeTexture(side: side, format: .rgba16Float, usage: [.shaderRead, .shaderWrite])
        guard let commandBuffer = queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        // Each vertical pass finishes reading the horizontal blur before the next cloud writes it.
        let scratch = kernels.contains { $0.count > 1 } ? try makeTexture(side: side, format: .rgba32Float, usage: work) : nil
        var fields: [MTLTexture] = []
        var variance: Float = 0
        for (index, weights) in kernels.enumerated() {
            let noise = try makeTexture(side: side, format: .rgba32Float, usage: work)
            var fieldSeed = seed &+ UInt32(index) &* 0x9e37_79b9
            try encode(pipelines.noise, textures: [noise], into: commandBuffer, side: side) { encoder in
                encoder.setBytes(&fieldSeed, length: 4, index: 0)
            }
            // A separable kernel's 2D sum of squares is the square of its 1D sum of squares.
            let squares = weights.reduce(0) { $0 + $1 * $1 }
            variance += squares * squares
            if weights.count > 1, let scratch {
                for horizontal in [true, false] {
                    let (from, to) = horizontal ? (noise, scratch) : (scratch, noise)
                    var params = (UInt32(weights.count / 2), UInt32(horizontal ? 1 : 0))
                    try encode(pipelines.blur, textures: [from, to], into: commandBuffer, side: side) { encoder in
                        encoder.setBytes(weights, length: weights.count * 4, index: 0)
                        encoder.setBytes(&params, length: 8, index: 1)
                    }
                }
            }
            fields.append(noise)
        }
        var scale = 1 / variance.squareRoot()
        try encode(pipelines.combine, textures: [fields[0], fields[fields.count - 1], output], into: commandBuffer, side: side) { encoder in
            encoder.setBytes(&scale, length: 4, index: 0)
        }
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let error = commandBuffer.error { throw error }
        return output
    }

    private func encode(_ pipeline: MTLComputePipelineState, textures: [MTLTexture], into commandBuffer: MTLCommandBuffer,
                        side: Int, arguments: (MTLComputeCommandEncoder) -> Void) throws {
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        encoder.setComputePipelineState(pipeline)
        for (index, texture) in textures.enumerated() { encoder.setTexture(texture, index: index) }
        arguments(encoder)
        encoder.dispatchPixels(pipeline, width: side, height: side)
        encoder.endEncoding()
    }

    /// The pixel-integrated Gaussian's weights: each tap is the Gaussian's mass over that pixel.
    static func kernel(sigma: Float) -> [Float] {
        guard sigma > 0.05 else { return [1] }
        let radius = max(1, Int((3 * sigma + 0.5).rounded(.up)))
        let weights = (-radius...radius).map { i -> Float in
            let scale = 1 / (sigma * Float(2).squareRoot())
            return 0.5 * (erf((Float(i) + 0.5) * scale) - erf((Float(i) - 0.5) * scale))
        }
        let total = weights.reduce(0, +)
        return weights.map { $0 / total }
    }
}

/// Full-resolution film-plane coordinates of a render of a crop. The default render covers the full gate.
public struct FilmGrainWindow: Sendable {
    public let x, y, width, height, fullLongSide: Int
    public init(x: Int, y: Int, width: Int, height: Int, fullLongSide: Int) throws {
        guard x >= 0, y >= 0, width > 0, height > 0, max(width, height) <= fullLongSide, fullLongSide <= Int(Int32.max),
            x <= fullLongSide - width, y <= fullLongSide - height
        else { throw StockError.badValue("invalid film grain window") }
        self.x = x; self.y = y; self.width = width; self.height = height; self.fullLongSide = fullLongSide
    }
}

/// The grain strips a develop lane holds across its frames (`FilmRenderer.render`'s `grainStrips`): structural grain's strip
/// kernels (`DyeCloudPrint.Strips`) print each fine cell's grain once a band of rows rather than once in every tile that reads it,
/// to the same bits, and a develop's GPU keeps no idle textures, so the lane keeps its strips here rather than make and free them
/// at every frame.
///
/// After each render the set holds exactly the strips that render's plan takes (`FilmRenderer.grainStripBytes`, which
/// `DevelopBudget` plans a frame's grain with): two half-float strips 160 rows tall as wide as the fine grid, 2,560 bytes a fine
/// column (17.9 MB at a 33 MP frame's 7,008), and for a picture reduced so far that a pixel averages several fine cells two float
/// strips 128 rows tall besides, 6,656 bytes a column in all. A render that takes other strips lets the ones it does not need go
/// before it makes its own, and a render that takes none (no structural grain, a grain window, a kernel wider than a strip) lets
/// them all go, so the set never holds more than the render under way plans, nor beyond the next render more than the last one
/// planned. `release()` lets them go at once, as a develop does when it is over.
///
/// Making a set starts the strip kernels' compile in the background on `gpu`, where a develop warms up, and a render given a set
/// waits for that compile rather than take the per-tile kernels, so no frame of a develop quietly prints the slower way. One render
/// uses a set at a time; a second waits for the first.
public final class FilmGrainStrips: @unchecked Sendable {
    /// Held from a render's start until its command buffer has completed, and by `release()`.
    let lock = NSLock()
    /// Under `lock`: the half-float pair and the float pair, as wide as the last render's fine grid, or empty.
    fileprivate var blurs: [MTLTexture] = []
    fileprivate var sums: [MTLTexture] = []
    private let stateLock = NSLock()
    private var lastRoute: DyeCloudPrint.Strips.Route?
    private var made = 0

    /// A set for renders on `gpu`, which starts the strip kernels' compile there in the background.
    public init(gpu: GPU) {
        if let pipes = try? gpu.filmPipelines() { pipes.cloudStrips.startCompile(qos: .userInitiated) }
    }

    /// The bytes the set holds now, as the GPU allocated them: after a render, `FilmRenderer.grainStripBytes` for its frame, or
    /// nothing where it took no strips.
    public var heldBytes: Int {
        lock.withLock { (blurs + sums).reduce(0) { $0 + $1.allocatedSize } }
    }

    /// The textures the set has made since it was made, for tests: a develop of frames of one size makes them once.
    public var texturesMade: Int { stateLock.withLock { made } }

    /// Whether the last render given the set printed its grain from strips, for tests and measurements.
    public var lastRenderTookStrips: Bool { stateLock.withLock { lastRoute != nil } }

    /// The strip kernel the last render given the set printed through, `nil` where it took the per-tile kernels.
    var lastStripRoute: DyeCloudPrint.Strips.Route? { stateLock.withLock { lastRoute } }

    /// Lets every strip go, as a develop does once it is over. A render under way finishes first.
    public func release() {
        lock.withLock {
            blurs = []
            sums = []
        }
    }

    /// Under `lock`, before a render encodes anything: lets go of what `plan` does not take, every strip when it takes none, so
    /// the render's own textures are never made beside strips of another size.
    fileprivate func fit(_ plan: DyeCloudPrint.StripPlan?) {
        guard let plan else {
            blurs = []
            sums = []
            return
        }
        if blurs.first?.width != plan.fineWidth { blurs = [] }
        if !plan.summed || sums.first?.width != plan.fineWidth { sums = [] }
    }

    /// Under `lock`: `count` textures of the pair `summed` names, made where the set does not hold them yet.
    fileprivate func pair(summed: Bool, width: Int, height: Int, format: MTLPixelFormat, device: MTLDevice) throws -> [MTLTexture] {
        let held = summed ? sums : blurs
        if held.count == 2, held.allSatisfy({ $0.width == width && $0.height == height && $0.pixelFormat == format }) { return held }
        if summed { sums = [] } else { blurs = [] }
        let made = try (0..<2).map { _ in
            try GPU.makeTexture(device: device, width: width, height: height, usage: [.shaderRead, .shaderWrite], pixelFormat: format)
        }
        stateLock.withLock { self.made += 2 }
        if summed { sums = made } else { blurs = made }
        return made
    }

    fileprivate func noteRoute(_ route: DyeCloudPrint.Strips.Route?) { stateLock.withLock { lastRoute = route } }
}

/// On a reduced preview the brick still lives on the Develop grid. The output averages the
/// printed, positive samples over each exact pixel footprint, including fractional edge cells.
struct DyeCloudPrint {
    private struct Brick {
        var origin = SIMD2<Int32>.zero
        var fineOrigin = SIMD2<Int32>.zero
        var full, outputSize: SIMD2<Int32>
        var radius: Int32
        var seed: UInt32
        var amount: Float
        var toned: UInt32
        var ratios: SIMD2<Float>
        var grainOrigin: SIMD2<Int32> = .zero
        var fineLimit: SIMD2<Int32> = .zero
        var tileWidth: Int32 = 0
        var first: UInt32 = 1
        var last: UInt32 = 1
    }

    /// Grain strips a render holds while its command buffer runs: from the texture pool, as a preview holds them
    /// (`FilmRenderer.render`'s `mayHoldGrainStrips`), or from a develop lane's set (`FilmGrainStrips`, `init(holding:)`); a render
    /// that gives none takes the per-tile kernels below, as a grain window's brick does.
    ///
    /// Each band of output rows makes its fine cells' innovations and their horizontal blurs once, into two half-float strips, and
    /// a picture reduced so far that a pixel averages several fine cells (`cloud_print_output_tile`'s) their vertical blurs too, into
    /// two float strips, where the per-tile kernels make them again in every tile that reads them. The same sums in the same order,
    /// so the same bits (`GrainStripExactnessTests`). Which strips a render takes is `stripPlan`'s, which `DevelopBudget` plans a
    /// develop's grain by (`FilmRenderer.grainStripBytes`).
    ///
    /// A develop lane's set keeps its strips from one frame to the next, and waits for the strip kernels' compile. A preview's strips
    /// come from the texture pool and go back to it when the render has completed, so a preview takes the same ones back at
    /// its next render. A pool that would not keep them, one that keeps nothing idle (a develop is running,
    /// `TexturePool.keepsIdleTextures`) or whose cap is smaller than a render's strips (a merge planner's or an off-window
    /// preview's GPU, `GPU.maxIdlePoolBytes`), would make and free them at every render: there the per-tile kernels run. So they do
    /// until the strip kernels have compiled, in the background, after the first render that may hold strips (`CloudStripPipelines`).
    /// A cap that holds the strips but not them and the render's own textures too keeps only some: the previews' 64 MiB pool, beside
    /// a 33 MP frame's 46.6 MB, made about two textures again a render at 2,190 pixels and five at 3,500 (none and one without
    /// strips), still well under the per-tile kernels' time.
    ///
    /// The strips are as wide as the fine grid, the develop's width for a reduced picture and the picture's own for a native one, and
    /// as tall whatever the picture's size, so a preview takes the same textures back from the pool at every size of a frame:
    /// `bytesPerFineColumn`, 2,560 bytes a fine column for the half-float pair (160 rows) and 4,096 more for the float pair (128
    /// rows), 17.9 MB and 46.6 MB at a 33 MP frame's 7,008. Nothing else makes them grow: a band covers at most `fineRows` fine rows,
    /// and a picture so small that one tile's fine cells take more rows than that, or a fine grid wider than a texture can be, takes the
    /// per-tile kernels.
    final class Strips {
        /// The fine rows a band covers at most.
        static let fineRows = 128
        /// The largest kernel radius a strip has rows for above and below its band.
        static let maxRadius = 16
        /// The half-float strips' rows: a band and its kernel's reach above and below.
        static let blurRows = fineRows + 2 * maxRadius
        /// The widest fine grid a strip can hold, a texture's widest.
        static let maxWidth = 16_384

        /// The bytes a render holds in strips a fine column, with the float pair (`summed`) or without.
        static func bytesPerFineColumn(summed: Bool) -> Int { 2 * blurRows * 8 + (summed ? 2 * fineRows * 16 : 0) }

        /// Which strip kernel printed a render.
        enum Route: Equatable {
            case native
            case outputTile
            case fineReduce(tile: Int)
        }

        /// The strips a render has taken from the pool, which it holds until its command buffer has completed.
        private(set) var textures: [PooledTexture] = []
        /// The strip kernel that printed the render, or `nil` where it took the per-tile kernels.
        fileprivate(set) var route: Route? {
            didSet { held?.noteRoute(route) }
        }
        /// The develop lane's set the render takes its strips from, in place of the pool (`FilmGrainStrips`).
        let held: FilmGrainStrips?

        /// Strips from the texture pool, as a preview holds them.
        init() { held = nil }

        /// Strips from a develop lane's set, which the render holds locked until it has completed.
        init(holding set: FilmGrainStrips) { held = set }

        /// A pair of strips, the float pair with `summed`, from the lane's set or the pool.
        fileprivate func take(summed: Bool, width: Int, height: Int, format: MTLPixelFormat, gpu: GPU) throws -> [MTLTexture] {
            if let held { return try held.pair(summed: summed, width: width, height: height, format: format, device: gpu.device) }
            let taken = try (0..<2).map { _ in try gpu.texturePool.acquire(width: width, height: height, pixelFormat: format) }
            textures += taken
            return taken.map(\.texture)
        }

        /// Takes the lane's set for a render, letting go of what `plan` does not take; `nil` for a pool's strips. The set's last route
        /// is cleared once the set is the render's, not before: a render waiting for another's would otherwise clear it before the
        /// other set its own, and report that route as its own.
        func lockForRender(_ plan: StripPlan?) -> FilmGrainStrips? {
            guard let held else { return nil }
            held.lock.lock()
            held.noteRoute(nil)
            held.fit(plan)
            return held
        }
    }

    /// The strips a whole-frame structural grain render takes, by the same rules `encode` follows (`Strips`): the kernel that
    /// prints it, its fine grid's width, and for a reduced picture the output rows a band covers.
    struct StripPlan: Equatable {
        let route: Strips.Route
        let fineWidth: Int
        /// A reduced picture's band of output rows, whole tiles of the route's side; a native picture's is `Strips.fineRows`.
        let bandRows: Int

        /// Whether the band's vertical blurs are made into the float pair, as the output tile's are.
        var summed: Bool { route == .outputTile }
        /// The bytes of the strips' texels, both pairs'.
        var bytes: Int { fineWidth * Strips.bytesPerFineColumn(summed: summed) }

        /// The bytes `device` allocates for the strips (`FilmGrainStrips`): each texture's size in a heap rounded up to a whole VM
        /// page, which is what an allocation of it takes, or a page more than it for a texture one to three texels wide, so never
        /// less. About 1 percent over `bytes` for a frame's (18,153,472 against 17,940,480 at a 33 MP frame's 7,008 columns).
        func allocatedBytes(on device: MTLDevice) -> Int {
            func pair(rows: Int, format: MTLPixelFormat) -> Int {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: fineWidth, height: rows,
                                                                          mipmapped: false)
                descriptor.usage = [.shaderRead, .shaderWrite]
                descriptor.storageMode = .shared
                let page = Int(getpagesize()), size = device.heapTextureSizeAndAlign(descriptor: descriptor).size
                return 2 * ((size + page - 1) / page * page)
            }
            return pair(rows: Strips.blurRows, format: .rgba16Float) + (summed ? pair(rows: Strips.fineRows, format: .rgba32Float) : 0)
        }
    }

    /// The fine grid a render of a frame `width` by `height` at `scale` of a develop of `picture` draws its grain on: the
    /// window's, the picture's, or the develop's size the scale gives.
    static func fineGrid(width: Int, height: Int, scale: Float, picture: (width: Int, height: Int)?,
                         window: FilmGrainWindow?) -> (width: Int, height: Int) {
        let n = max(width, height)
        let developed = GrainModel.developLongSide(longSide: n, scale: scale)
        let fw =
            window?.width ?? picture?.width
            ?? max(width, Int((Double(width) * Double(developed) / Double(n)).rounded()))
        let fh =
            window?.height ?? picture?.height
            ?? max(height, Int((Double(height) * Double(developed) / Double(n)).rounded()))
        return (fw, fh)
    }

    /// The cloud kernels' half taps for the band's finest and coarsest clouds at the fine grid's pitch, and that pitch.
    static func cloudKernels(_ model: StructuralGrain, filmFormat: FilmFormat, fine: (width: Int, height: Int),
                             window: FilmGrainWindow?) -> (kernels: [[Float]], diameters: [Float], pitch: Double) {
        let pitch = Double(filmFormat.longEdgeMicrometres) / Double(window?.fullLongSide ?? max(fine.width, fine.height))
        let diameters = [model.bandCloudDiametersUm[0], model.bandCloudDiametersUm.last!]
        let kernels = diameters.map { diameter in
            let taps = GrainField.kernel(sigma: Float(Double(diameter) * sqrt(4.082) / (2 * Double.pi * pitch)))
            let norm = sqrt(taps.reduce(0) { $0 + $1 * $1 })
            return taps.suffix(from: taps.count / 2).map { $0 / norm }
        }
        return (kernels, diameters, pitch)
    }

    /// The strips a structural grain render of a frame `width` by `height` on a fine grid `fw` by `fh` with kernels of `radius`
    /// takes, `nil` where it takes the per-tile kernels: a grain window, a kernel wider than a strip's rows, a fine grid wider than a
    /// texture, a reduced picture whose positions overflow 32-bit products or whose band of one tile takes more fine rows than a
    /// strip holds, and a picture the 8-pixel output tile takes but its strips cannot. The branches are `encode`'s, which takes
    /// strips only where this says so; a GPU whose pipelines cannot run a branch takes the per-tile kernels, holding less.
    static func stripPlan(width: Int, height: Int, fw: Int, fh: Int, radius: Int, windowed: Bool) -> StripPlan? {
        guard !windowed, radius <= Strips.maxRadius, fw <= Strips.maxWidth else { return nil }
        if fw == width, fh == height { return StripPlan(route: .native, fineWidth: fw, bandRows: Strips.fineRows) }
        let narrow = (fw + 1) * width < Int(Int32.max) && (fh + 1) * height < Int(Int32.max)
        /// Bands of whole tiles of `tile` rows whose fine rows fit a strip, or `nil`.
        func band(tile: Int) -> Int? {
            // A band's fine rows are at most one more than its output rows' share of the fine grid, rounded up: at most
            // `Strips.fineRows` for bands of up to `fineRows - 1` rows' share.
            let band = max(tile, (Strips.fineRows - 1) * height / fh / tile * tile)
            var most = 0
            for y0 in stride(from: 0, to: height, by: band) {
                let fine = stripFineRows(y0, min(height, y0 + band), fh: fh, height: height)
                most = max(most, fine.bottom - fine.top)
            }
            return most <= Strips.fineRows ? band : nil
        }
        let maxFineFor8X = (8 * fw + width - 1) / width + 1
        let maxFineFor8Y = (8 * fh + height - 1) / height + 1
        if radius <= 8, maxFineFor8X <= 28, maxFineFor8Y <= 28 {
            guard narrow, let rows = band(tile: 8) else { return nil }
            return StripPlan(route: .outputTile, fineWidth: fw, bandRows: rows)
        }
        let tile = fineReduceTile(width: width, height: height, fw: fw, fh: fh)
        guard narrow, let rows = band(tile: tile) else { return nil }
        return StripPlan(route: .fineReduce(tile: tile), fineWidth: fw, bandRows: rows)
    }

    /// The fine rows output rows `y0` to `y1` of a picture `height` tall cover on a fine grid `fh` tall.
    static func stripFineRows(_ y0: Int, _ y1: Int, fh: Int, height: Int) -> (top: Int, bottom: Int) {
        (y0 * fh / height, (y1 * fh + height - 1) / height)
    }

    /// The fine reduce's tile side: 2 where a 2-pixel tile's fine cells fit its kernel, else 1.
    static func fineReduceTile(width: Int, height: Int, fw: Int, fh: Int) -> Int {
        let maxFineFor2X = (2 * fw + width - 1) / width + 1
        let maxFineFor2Y = (2 * fh + height - 1) / height + 1
        return (maxFineFor2X <= 16 && maxFineFor2Y <= 16) ? 2 : 1
    }

    /// Keep the 16-column reduction order. Only omit complete trailing SIMD groups that would sum zeros.
    /// Whole tiles start at multiples of `tile`, so an integral span has no fractional edges. Otherwise
    /// the two edges together can cover up to two extra rows. Larger tiles iterate in 16-row chunks.
    static func fineReduceRows(tile: Int, height: Int, fh: Int, simdWidth: Int) -> Int {
        guard simdWidth > 0, 256.isMultiple(of: simdWidth) else { return 16 }
        let (whole, remainder) = (tile * fh).quotientAndRemainder(dividingBy: height)
        let maximum = whole + (remainder == 0 ? 0 : 2)
        let rows = max(1, simdWidth / 16)
        return min(16, (maximum + rows - 1) / rows * rows)
    }

    /// The strips a whole-frame render of `frame` through `stock` with `settings` takes (`stripPlan`), `nil` where it has no
    /// structural grain or takes the per-tile kernels.
    static func stripPlan(stock: Stock, settings: DevelopSettings, width: Int, height: Int, scale: Float,
                          picture: (width: Int, height: Int)?, window: FilmGrainWindow?) -> StripPlan? {
        guard settings.grain > 0, let model = stock.structuralGrain, stock.grain != nil, window == nil else { return nil }
        let fine = fineGrid(width: width, height: height, scale: scale, picture: picture, window: nil)
        let radius = cloudKernels(model, filmFormat: settings.filmFormat, fine: fine, window: nil).kernels.map(\.count).max()! - 1
        return stripPlan(width: width, height: height, fw: fine.width, fh: fine.height, radius: radius, windowed: false)
    }

    /// Mirrors `CloudStripRows`: a strip's texel (0, 0) is reference cell `cellOrigin`.
    private struct StripRows {
        var cellOrigin: SIMD2<Int32>
        var width, rows, radius: Int32
        var seed: UInt32
    }

    /// Mirrors `CloudStrip`: a band's output rows, and the first fine row of its vertical blurs.
    private struct StripBand {
        var firstRow, endRow, fineTop: Int32
        var unused: Int32 = 0
    }

    static func finishCurves(_ curves: ToneCurves, gpu: GPU, placeholder: MTLTexture) throws -> (
        MTLTexture, ToneCurveParameters
    ) {
        var cp = ToneCurveParameters()
        var curveTexture = placeholder
        if curves.hasEffect {
            let channels = try curves.compiled().channels
            let count = channels[0].samples.count
            cp.tableSize = UInt32(count)
            cp.finiteOutput = curves.version == "2026-10-09-curves-2" ? 1 : 0
            for c in channels.indices {
                cp.startSlope[c] = channels[c].startSlope; cp.endSlope[c] = channels[c].endSlope
                if channels[c].active { cp.activeMask |= 1 << UInt32(c) }
            }
            curveTexture = try GPU.makeTexture(
                device: gpu.device, width: count, height: 1, usage: .shaderRead, pixelFormat: .rgba32Float)
            let values = (0..<count).map { i in
                SIMD4(channels[0].samples[i], channels[1].samples[i], channels[2].samples[i], channels[3].samples[i])
            }
            curveTexture.replace(
                region: MTLRegionMake2D(0, 0, count, 1), mipmapLevel: 0, withBytes: values, bytesPerRow: count * 16)
        }
        return (curveTexture, cp)
    }

    @discardableResult static func encode(
        gpu: GPU, frame: LinearFrame, stock: Stock, settings: DevelopSettings,
        densities: MTLTexture, output: MTLTexture, lut: MTLTexture, params: PrintParams,
        tone: [SIMD4<Float>]?, presence: PresencePrintParameters, window: FilmGrainWindow? = nil, sharpening: [Float]? = nil,
        strips: Strips? = nil, into cb: MTLCommandBuffer
    ) throws -> Int {
        guard let model = stock.structuralGrain, let grain = stock.grain else { return 0 }
        let (fw, fh) = fineGrid(width: frame.width, height: frame.height, scale: frame.scale,
                                picture: frame.picture.map { ($0.width, $0.height) }, window: window)
        let (kernels, diameters, pitch) = cloudKernels(model, filmFormat: settings.filmFormat, fine: (fw, fh), window: window)
        let radius = kernels.map(\.count).max()! - 1
        let taps = (0...radius).map { i in
            SIMD2(i < kernels[0].count ? kernels[0][i] : 0, i < kernels[1].count ? kernels[1][i] : 0)
        }
        var brick = Brick(
            full: SIMD2(Int32(fw), Int32(fh)), outputSize: SIMD2(Int32(frame.width), Int32(frame.height)),
            radius: Int32(radius), seed: settings.grainSeed, amount: settings.grain, toned: tone == nil ? 0 : 1,
            ratios: SIMD2(diameters.map { Float(GrainModel.apertureRatio(diameter: Double($0), pitch: pitch)) }))
        brick.grainOrigin = SIMD2(Int32(window?.x ?? 0), Int32(window?.y ?? 0))
        var table = grain.sampled().enumerated().map { i, sigma -> SIMD4<Float> in
            let d = Float(i) / 255 * stock.densityRange, knots = model.densityKnotsNet,
                shares = model.fineVarianceShare48
            let high = knots.firstIndex(where: { $0 >= d }) ?? knots.count - 1, low = max(0, high - 1)
            let t = low == high ? 0 : min(1, max(0, (d - knots[low]) / (knots[high] - knots[low])))
            return SIMD4(sigma, shares[low] + t * (shares[high] - shares[low]))
        }
        table[0] = SIMD4(.zero, table[0].w)  // A positive variable with zero mean has zero variance.
        guard let weights = gpu.device.makeBuffer(bytes: taps, length: taps.count * 8),
            let samples = gpu.device.makeBuffer(bytes: table, length: table.count * 16)
        else { throw GPUError.textureAllocation }
        let pipes = try gpu.filmPipelines()
        let curves = settings.manual.adjustments.curves
        var (curveTexture, cp) = try Self.finishCurves(curves, gpu: gpu, placeholder: densities)
        var printParams = params, manual = try settings.manual.parameters, presence = presence,
            info = PrintToneTableInfo()
        let tone = tone ?? [.zero]
        let sharpWeights = sharpening ?? [1]

        func bindFast(_ e: MTLComputeCommandEncoder) {
            for (i, t) in [densities, output, lut, curveTexture, pipes.cloudGammaLUT].enumerated() {
                e.setTexture(t, index: i)
            }
            e.setBytes(&brick, length: MemoryLayout<Brick>.stride, index: 0)
            e.setBuffer(weights, offset: 0, index: 1)
            e.setBuffer(samples, offset: 0, index: 2)
            e.setBytes(&printParams, length: MemoryLayout<PrintParams>.stride, index: 3)
            e.setBytes(&manual, length: MemoryLayout<ManualCurveParameters>.stride, index: 4)
            e.setBytes(&cp, length: MemoryLayout<ToneCurveParameters>.stride, index: 5)
            e.setBytes(&presence, length: MemoryLayout<PresencePrintParameters>.stride, index: 6)
            e.setBytes(tone, length: tone.count * 16, index: 7)
            e.setBytes(&info, length: MemoryLayout<PrintToneTableInfo>.stride, index: 8)
            e.setBytes(sharpWeights, length: sharpWeights.count * MemoryLayout<Float>.stride, index: 9)
        }

        // The strips the render takes, where it may hold strips and they can run (`Strips`, `stripPlan`): none for a window, a kernel
        // wider than a strip's rows, a fine grid wider than a texture or a band too tall, and from the pool none where it would not keep
        // them or before the kernels are compiled. A develop lane's set waits for the compile its making started (`FilmGrainStrips`).
        let plan = strips == nil ? nil : stripPlan(width: frame.width, height: frame.height, fw: fw, fh: fh, radius: radius,
                                                   windowed: window != nil)
        let stripKernels = strips.flatMap { strips -> CloudStripPipelines.Kernels? in
            guard plan != nil else { return nil }
            let kernels: CloudStripPipelines.Kernels
            if strips.held != nil {
                guard let compiled = try? pipes.cloudStrips.kernels() else { return nil }
                kernels = compiled
            } else {
                guard let plan, gpu.texturePool.keepsIdleTextures, gpu.maxIdlePoolBytes >= plan.bytes,
                      let compiled = pipes.cloudStrips.kernelsIfCompiled() else { return nil }
                kernels = compiled
            }
            return kernels.horizontal.maxTotalThreadsPerThreadgroup >= 256 ? kernels : nil
        }

        /// The innovations of `rows`' cells, blurred along the rows, into `blurs`.
        func stripHorizontal(_ kernels: CloudStripPipelines.Kernels, _ rows: inout StripRows, into blurs: [MTLTexture]) throws {
            guard let e = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
            let span = 256 - 2 * Int(rows.radius)
            e.setComputePipelineState(kernels.horizontal)
            e.setTexture(blurs[0], index: 0); e.setTexture(blurs[1], index: 1)
            e.setBytes(&rows, length: MemoryLayout<StripRows>.stride, index: 0)
            e.setBuffer(weights, offset: 0, index: 1)
            e.dispatchThreadgroups(MTLSize(width: (Int(rows.width) + span - 1) / span, height: Int(rows.rows), depth: 1),
                                   threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            e.endEncoding()
        }

        /// A band's print through `pipeline`, reading its grain from `read`.
        func stripPrint(_ pipeline: MTLComputePipelineState, band: inout StripBand, read: [MTLTexture], groups: MTLSize,
                        groupRows: Int = 16) throws {
            guard let e = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
            e.setComputePipelineState(pipeline)
            bindFast(e)
            e.setTexture(read[0], index: 5); e.setTexture(read[1], index: 6)
            e.setBytes(&band, length: MemoryLayout<StripBand>.stride, index: 10)
            e.dispatchThreadgroups(groups, threadsPerThreadgroup: MTLSize(width: 16, height: groupRows, depth: 1))
            e.endEncoding()
        }

        /// A native picture from strips, 128 output rows a band, or `nil` where the plan takes none or the strip kernel cannot run.
        func stripNative() throws -> Int? {
            guard let strips, let plan, plan.route == .native, let kernels = stripKernels,
                  kernels.native.maxTotalThreadsPerThreadgroup >= 256 else { return nil }
            let band = plan.bandRows
            let blurs = try strips.take(summed: false, width: fw, height: Strips.blurRows, format: .rgba16Float, gpu: gpu)
            for y0 in stride(from: 0, to: frame.height, by: band) {
                let y1 = min(frame.height, y0 + band)
                var rows = StripRows(cellOrigin: SIMD2(brick.grainOrigin.x, Int32(y0) + brick.grainOrigin.y - Int32(radius)),
                                     width: Int32(fw), rows: Int32(y1 - y0 + 2 * radius), radius: Int32(radius), seed: brick.seed)
                try stripHorizontal(kernels, &rows, into: blurs)
                var strip = StripBand(firstRow: Int32(y0), endRow: Int32(y1), fineTop: 0)
                try stripPrint(kernels.native, band: &strip, read: blurs,
                               groups: MTLSize(width: (frame.width + 15) / 16, height: (y1 - y0 + 15) / 16, depth: 1))
            }
            strips.route = .native
            return samples.allocatedSize + weights.allocatedSize + blurs.reduce(0) { $0 + $1.allocatedSize }
        }

        /// A reduced picture from strips: bands of whole tiles of `tile` output rows, each over the fine rows its pixels cover, at most
        /// `Strips.fineRows` (`stripPlan`). With `summed` the band's vertical blurs are made once a fine cell for the print kernel to
        /// read; without, it makes them itself. `nil` where the plan takes other strips or none, or the strip kernel cannot run.
        func stripReduced(_ pipeline: KeyPath<CloudStripPipelines.Kernels, MTLComputePipelineState>, route: Strips.Route) throws -> Int? {
            guard let strips, let plan, plan.route == route, let kernels = stripKernels,
                  kernels[keyPath: pipeline].maxTotalThreadsPerThreadgroup >= 256 else {
                return nil
            }
            let state = kernels[keyPath: pipeline]
            let band = plan.bandRows, summed = plan.summed, tile: Int, groupRows: Int
            switch route {
            case .native: return nil
            case .outputTile:
                tile = 8
                groupRows = 16
            case .fineReduce(let side):
                tile = side
                groupRows = fineReduceRows(tile: side, height: frame.height, fh: fh, simdWidth: state.threadExecutionWidth)
            }
            let blurs = try strips.take(summed: false, width: fw, height: Strips.blurRows, format: .rgba16Float, gpu: gpu)
            let sums = summed ? try strips.take(summed: true, width: fw, height: Strips.fineRows, format: .rgba32Float, gpu: gpu) : []
            for y0 in stride(from: 0, to: frame.height, by: band) {
                let y1 = min(frame.height, y0 + band), fine = stripFineRows(y0, y1, fh: fh, height: frame.height)
                var rows = StripRows(cellOrigin: SIMD2(brick.grainOrigin.x, Int32(fine.top) + brick.grainOrigin.y - Int32(radius)),
                                     width: Int32(fw), rows: Int32(fine.bottom - fine.top + 2 * radius), radius: Int32(radius),
                                     seed: brick.seed)
                try stripHorizontal(kernels, &rows, into: blurs)
                if summed {
                    rows.rows = Int32(fine.bottom - fine.top)
                    guard let e = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
                    e.setComputePipelineState(kernels.vertical)
                    e.setTexture(blurs[0], index: 0); e.setTexture(blurs[1], index: 1)
                    e.setTexture(sums[0], index: 2); e.setTexture(sums[1], index: 3)
                    e.setBytes(&rows, length: MemoryLayout<StripRows>.stride, index: 0)
                    e.setBuffer(weights, offset: 0, index: 1)
                    e.dispatchPixels(kernels.vertical, width: fw, height: Int(rows.rows))
                    e.endEncoding()
                }
                var strip = StripBand(firstRow: Int32(y0), endRow: Int32(y1), fineTop: Int32(fine.top))
                try stripPrint(state, band: &strip, read: summed ? sums : blurs,
                               groups: MTLSize(width: (frame.width + tile - 1) / tile, height: (y1 - y0 + tile - 1) / tile, depth: 1),
                               groupRows: groupRows)
            }
            strips.route = route
            return samples.allocatedSize + weights.allocatedSize + (blurs + sums).reduce(0) { $0 + $1.allocatedSize }
        }

        if radius <= 16, fw == frame.width, fh == frame.height, pipes.cloudPrintNative.maxTotalThreadsPerThreadgroup >= 256 {
            if let bytes = try stripNative() { return bytes }
            guard let e = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
            e.setComputePipelineState(pipes.cloudPrintNative)
            bindFast(e)
            let groups = MTLSize(width: (frame.width + 15) / 16, height: (frame.height + 15) / 16, depth: 1)
            e.dispatchThreadgroups(groups, threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            e.endEncoding()
            return samples.allocatedSize + weights.allocatedSize
        }

        // A reduced picture's kernels find a pixel's fine cells in 32-bit integers where the products of a fine and an output
        // position fit, the same quotients as the 64-bit ones (`cloud_print_*_narrow`).
        let narrow = (fw + 1) * frame.width < Int(Int32.max) && (fh + 1) * frame.height < Int(Int32.max)
        let maxFineFor8X = (8 * fw + frame.width - 1) / frame.width + 1
        let maxFineFor8Y = (8 * fh + frame.height - 1) / frame.height + 1
        if radius <= 8, maxFineFor8X <= 28, maxFineFor8Y <= 28, pipes.cloudPrintOutputTile.maxTotalThreadsPerThreadgroup >= 64 {
            if let bytes = try stripReduced(\.outputTile, route: .outputTile) { return bytes }
            let pipeline = narrow && pipes.cloudPrintOutputTileNarrow.maxTotalThreadsPerThreadgroup >= 64
                ? pipes.cloudPrintOutputTileNarrow : pipes.cloudPrintOutputTile
            guard let e = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
            e.setComputePipelineState(pipeline)
            bindFast(e)
            let groups = MTLSize(width: (frame.width + 7) / 8, height: (frame.height + 7) / 8, depth: 1)
            e.dispatchThreadgroups(groups, threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
            e.endEncoding()
            return samples.allocatedSize + weights.allocatedSize
        }

        if radius <= 16, pipes.cloudPrintFineReduce.maxTotalThreadsPerThreadgroup >= 256 {
            let tileSide = fineReduceTile(width: frame.width, height: frame.height, fw: fw, fh: fh)
            brick.tileWidth = Int32(tileSide)
            if let bytes = try stripReduced(\.fineReduce, route: .fineReduce(tile: tileSide)) { return bytes }
            let pipeline = narrow && pipes.cloudPrintFineReduceNarrow.maxTotalThreadsPerThreadgroup >= 256
                ? pipes.cloudPrintFineReduceNarrow : pipes.cloudPrintFineReduce
            guard let e = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
            e.setComputePipelineState(pipeline)
            bindFast(e)
            let groups = MTLSize(width: (frame.width + tileSide - 1) / tileSide,
                                 height: (frame.height + tileSide - 1) / tileSide, depth: 1)
            e.dispatchThreadgroups(groups, threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            e.endEncoding()
            return samples.allocatedSize + weights.allocatedSize
        }

        let span = max(1, 256 - 2 * max(0, radius - 16))
        let tw = max(1, (span - 1) * frame.width / fw), th = max(1, (span - 1) * frame.height / fh)
        func end(_ pos: Int, _ full: Int, _ n: Int) -> Int { (pos * full + n - 1) / n }
        let width = min(span, fw, end(tw, fw, frame.width) + 1)
        let coreHeight = min(span, fh, end(th, fh, frame.height) + 1)
        let height = coreHeight + 2 * radius
        let a = try gpu.makeTexture(width: width, height: height), b = try gpu.makeTexture(width: width, height: height)
        let splitsFootprint =
            (fw + frame.width - 1) / frame.width + 1 > span || (fh + frame.height - 1) / frame.height + 1 > span
        guard let partial = gpu.device.makeBuffer(length: splitsFootprint ? tw * th * 16 : 16) else {
            throw GPUError.textureAllocation
        }
        for y in stride(from: 0, to: frame.height, by: th) {
            for x in stride(from: 0, to: frame.width, by: tw) {
                let w = min(tw, frame.width - x), h = min(th, frame.height - y)
                let left = x * fw / frame.width, top = y * fh / frame.height
                let right = end(x + w, fw, frame.width), bottom = end(y + h, fh, frame.height)
                brick.origin = SIMD2(Int32(x), Int32(y)); brick.tileWidth = Int32(w)
                for fy in stride(from: top, to: bottom, by: coreHeight) {
                    for fx in stride(from: left, to: right, by: width) {
                        let edgeX = min(right, fx + width), edgeY = min(bottom, fy + coreHeight)
                        brick.fineOrigin = SIMD2(Int32(fx), Int32(fy))
                        brick.fineLimit = SIMD2(Int32(edgeX), Int32(edgeY))
                        brick.first = fx == left && fy == top ? 1 : 0
                        brick.last = edgeX == right && edgeY == bottom ? 1 : 0
                        guard let noise = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
                        noise.setComputePipelineState(pipes.cloudHorizontal)
                        noise.setBytes(&brick, length: MemoryLayout<Brick>.stride, index: 0);
                        noise.setBuffer(weights, offset: 0, index: 1)
                        noise.setTexture(a, index: 0); noise.setTexture(b, index: 1)
                        noise.dispatchPixels(pipes.cloudHorizontal, width: edgeX - fx, height: edgeY - fy + 2 * radius)
                        noise.endEncoding()
                        guard let e = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
                        e.setComputePipelineState(pipes.cloudPrint)
                        for (i, t) in [densities, output, lut, a, b, curveTexture].enumerated() {
                            e.setTexture(t, index: i)
                        }
                        e.setBytes(&brick, length: MemoryLayout<Brick>.stride, index: 0);
                        e.setBuffer(weights, offset: 0, index: 1)
                        e.setBuffer(samples, offset: 0, index: 2);
                        e.setBytes(&printParams, length: MemoryLayout<PrintParams>.stride, index: 3)
                        e.setBytes(&manual, length: MemoryLayout<ManualCurveParameters>.stride, index: 4)
                        e.setBytes(&cp, length: MemoryLayout<ToneCurveParameters>.stride, index: 5)
                        e.setBytes(&presence, length: MemoryLayout<PresencePrintParameters>.stride, index: 6)
                        e.setBytes(tone, length: tone.count * 16, index: 7);
                        e.setBytes(&info, length: MemoryLayout<PrintToneTableInfo>.stride, index: 8)
                        e.setBuffer(partial, offset: 0, index: 9)
                        e.setBytes(sharpWeights, length: sharpWeights.count * MemoryLayout<Float>.stride, index: 10)
                        e.dispatchPixels(pipes.cloudPrint, width: w, height: h); e.endEncoding()
                    }
                }
            }
        }
        return a.allocatedSize + b.allocatedSize + partial.allocatedSize + samples.allocatedSize + weights.allocatedSize
    }
}

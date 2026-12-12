import Foundation
import Metal

/// Repairs in-window chroma from nearby out-of-window camera hues, preserving luminance.
public final class Defringe {
    public static let version = "2026-11-14-2-kernel-l"

    public struct HueTrack: Sendable {
        public static let feather: Float = 3.2
        public let knots: [Float]
        public let strength: [Float]
        public static let purple = HueTrack(
            knots: [
                247.9, 253.8, 259.9, 266.3, 273.5, 281.5, 290.3, 300.1, 312.2, 327.8, 351.1,
                377.8, 393.7, 404.4, 412.5, 418.1, 425.1, 430.1, 435.1, 440.1, 445.1,
            ],
            strength: strengths(
                points: [
                    245: 0, 250: 0.35, 255: 0.48, 260: 0.46, 265: 0.47, 270: 0.48,
                    275: 0.50, 280: 0.52, 285: 0.55, 290: 0.60, 295: 0.66, 300: 0.73, 305: 0.82, 310: 0.92,
                    40: 0.89, 45: 0.74, 50: 0.61, 55: 0.52, 60: 0.46, 65: 0.44, 70: 0.43, 75: 0.46,
                    80: 0.51, 85: 0.58, 90: 0.11, 95: 0,
                ], plateau: { $0 >= 315 || $0 <= 35 }, level: 1))
        public static let green = HueTrack(
            knots: [
                87.3, 92.2, 99.2, 106.5, 114.7, 126.5, 140.6, 156.9, 175.2, 193.2, 207.0,
                217.8, 226.9, 233.5, 240.2, 245.9, 250.9, 255.8, 260.6, 265.5, 270.3,
            ],
            strength: strengths(
                points: [
                    80: 0, 85: 0.37, 90: 0.66, 95: 0.78, 100: 0.95, 230: 0.87, 235: 0.76,
                    240: 0.66, 245: 0.57, 250: 0.51, 255: 0.47, 260: 0.45, 265: 0.46, 270: 0.47, 275: 0.31,
                    280: 0,
                ],
                plateau: { (105...225).contains($0) }, level: 0.98))

        private static func strengths(points: [Int: Float], plateau: (Int) -> Bool, level: Float)
            -> [Float]
        {
            stride(from: 0, to: 360, by: 5).map { points[$0] ?? (plateau($0) ? level : 0) }
        }
        private func wrappedAngle(_ angle: Float) -> Float {
            var a = angle.truncatingRemainder(dividingBy: 360)
            if a < 0 { a += 360 }
            // A tiny negative angle can round to a full turn, past the last strength bin.
            return a == 360 ? 0 : a
        }
        public func coordinate(of angle: Float) -> Float {
            coordinate(wrapped: wrappedAngle(angle))
        }
        private func coordinate(wrapped angle: Float) -> Float {
            var a = angle
            // Pick the turn nearest the track's midpoint, including the gap beyond its ends.
            if a < (knots[0] + knots[20]) / 2 - 180 { a += 360 }
            let i = min(max((0..<20).last(where: { knots[$0] <= a }) ?? 0, 0), 19)
            return Float(i * 5) + 5 * (a - knots[i]) / (knots[i + 1] - knots[i])
        }
        public func score(angle: Float, low: Float, high: Float) -> Float {
            guard angle.isFinite else { return 0 }
            let a = wrappedAngle(angle)
            let x = a / 5
            let i = Int(x)
            let k = strength[i] + (strength[(i + 1) % 72] - strength[i]) * (x - Float(i))
            let t = coordinate(wrapped: a)
            let f = Self.feather
            return k * min(max((t - low + f) / f, 0), 1) * min(max((high + f - t) / f, 0), 1)
        }

        /// Invert the monotone track once per repair. The flags pass tests the arc by its centre
        /// direction and cosine of its half-width, including windows that cross 360 degrees.
        fileprivate func selectionArc(for band: DefringeParameters.Band?) -> SIMD3<Float> {
            guard let band else { return .zero }
            func radians(_ coordinate: Float) -> Float {
                let x = coordinate / 5
                // Extrapolate the first and last segments for the feather beyond 0 and 100.
                let i = min(max(Int(x), 0), knots.count - 2)
                return (knots[i] + (knots[i + 1] - knots[i]) * (x - Float(i))) * (.pi / 180)
            }
            // Keep the flags pass's rounding margin in track coordinates.
            let padding = Self.feather + 0.05
            let start = radians(band.hueLow - padding), end = radians(band.hueHigh + padding)
            let centre = (start + end) / 2
            return SIMD3(cos(centre), sin(centre), cos((end - start) / 2))
        }
    }

    public enum Constants {
        static let chromaLow: Float = 0.06, chromaHigh: Float = 0.10
        static let shadowFloor: Float = 0.004, donorColour: Float = 0.8
        static let frontier: Float = 0.075, leastReach: Float = 0.25
    }
    public static func reach(amount: Float) -> Float { amount }
    static func runs(amount: Float, scale: Float) -> Bool {
        amount > 0 && reach(amount: amount) * scale >= Constants.leastReach
    }
    private struct Pipelines {
        let measure: MTLComputePipelineState, flags: MTLComputePipelineState
        let horizontal: MTLComputePipelineState, repair: MTLComputePipelineState
    }

    private static let pipelineLock = NSLock()
    nonisolated(unsafe) private static var cachedPipelines: [ObjectIdentifier: Pipelines] = [:]
    // The kernels' 8-row blocks, the horizontal pass's columns per threadgroup (main's 128), the repair's threads per threadgroup
    // (8 blocks, as the flags pass counts its groups), and the reach of the widest amount at full size.
    private static let blockRows = 8, span = 128, repairThreads = 64, widestReach = 20

    var bandRows = 512
    private let gpu: GPU
    private let pipelines: Pipelines
    private let tables: MTLBuffer
    private struct Parameters {
        var firstRow: UInt32, scratchFirstRow: UInt32
        var purpleRadius: Float, purpleLow: Float, purpleHigh: Float
        var greenRadius: Float, greenLow: Float, greenHigh: Float
        var chromaLow = Constants.chromaLow, chromaHigh = Constants.chromaHigh
        var y0 = Constants.shadowFloor, donorColour = Constants.donorColour
        var frontier = Constants.frontier, feather = HueTrack.feather
        var endRow: UInt32 = 0, layerRows: UInt32 = 0, colours: UInt32 = 1
        var purpleArc: SIMD3<Float>, greenArc: SIMD3<Float>
    }
    public init(gpu: GPU) throws {
        let device = gpu.device
        let key = ObjectIdentifier(device)
        pipelines = try Self.pipelineLock.withLock {
            if let cached = Self.cachedPipelines[key] { return cached }
            let library = try device.makeLibrary(source: ShaderSource.defringe, options: nil)
            func pipeline(_ name: String) throws -> MTLComputePipelineState {
                guard let function = library.makeFunction(name: name) else {
                    throw GPUError.shaderFunctionMissing(name)
                }
                return try device.makeComputePipelineState(function: function)
            }
            let made = Pipelines(measure: try pipeline("defringe_measure"), flags: try pipeline("defringe_flags"),
                                 horizontal: try pipeline("defringe_horizontal"), repair: try pipeline("defringe_repair"))
            Self.cachedPipelines[key] = made
            return made
        }
        let values =
            HueTrack.purple.knots + HueTrack.purple.strength + HueTrack.green.knots
            + HueTrack.green.strength
        guard
            let buffer = values.withUnsafeBytes({
                device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
            })
        else { throw GPUError.textureAllocation }
        tables = buffer
        self.gpu = gpu
    }
    /// Main's (c4850806) horizontal sums and repair, bit for bit, run only where they may change a pixel: per band of rows, a pass
    /// copies the scene and marks the 8-row blocks of a column with a pixel either band may weigh, the horizontal pass makes the
    /// sums within reach of those, and the repair takes the marked blocks' pixels from a list (ShaderSource.defringe).
    func repair(
        _ source: MTLTexture, into destination: MTLTexture, with parameters: DefringeParameters,
        scale: Float
    ) throws {
        precondition(
            source !== destination && source.pixelFormat == .rgba16Float
                && destination.pixelFormat == .rgba16Float
                && source.width == destination.width && source.height == destination.height)
        func radius(_ band: DefringeParameters.Band?) -> Float {
            guard let band, Self.runs(amount: band.amount, scale: scale) else { return 0 }
            return Self.reach(amount: band.amount) * scale
        }
        var p = Parameters(
            firstRow: 0, scratchFirstRow: 0, purpleRadius: radius(parameters.purple),
            purpleLow: parameters.purple?.hueLow ?? 0, purpleHigh: parameters.purple?.hueHigh ?? 0,
            greenRadius: radius(parameters.green), greenLow: parameters.green?.hueLow ?? 0,
            greenHigh: parameters.green?.hueHigh ?? 0,
            purpleArc: HueTrack.purple.selectionArc(for: parameters.purple),
            greenArc: HueTrack.green.selectionArc(for: parameters.green))
        let colours = p.purpleRadius > 0 && p.greenRadius > 0 ? 2 : 1
        let halo = Int(ceil(max(p.purpleRadius, p.greenRadius)))
        // A listed block packs its column and block into 16 bits each.
        precondition(source.width <= 1 << 16 && bandRows <= 1 << 19)
        let width = source.width, height = source.height
        // The sums come from the pool, a band's rows and the reach of the widest amount either side whatever the amounts, so a
        // slider's drag reuses one texture: each colour's sums in a layer of rows.
        let layerRows = min(height, bandRows + 2 * max(halo, Self.widestReach))
        let blocks = (min(height, bandRows) + Self.blockRows - 1) / Self.blockRows
        let spansPerRow = (width + Self.span - 1) / Self.span
        let sums = try gpu.texturePool.acquire(width: width, height: layerRows * colours, pixelFormat: .rgba32Float)
        let flagsDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Uint, width: width, height: blocks, mipmapped: false)
        flagsDescriptor.storageMode = .private
        flagsDescriptor.usage = [.shaderRead, .shaderWrite]
        guard let flags = gpu.device.makeTexture(descriptor: flagsDescriptor) else { throw GPUError.textureAllocation }
        p.layerRows = UInt32(layerRows)
        p.colours = UInt32(colours)
        let bands = (height + bandRows - 1) / bandRows
        // Per band of rows: the repair's listed blocks and its threadgroups (with the dispatch's other two sizes, 1), counted by the
        // flags pass from zero, and the spans' marks, ORed by it into zeros.
        guard let control = gpu.device.makeBuffer(length: 16 * bands, options: .storageModeShared),
              let spans = gpu.device.makeBuffer(length: 4 * spansPerRow * blocks * bands, options: .storageModeShared),
              let list = gpu.device.makeBuffer(length: 4 * width * blocks, options: .storageModePrivate)
        else { throw GPUError.textureAllocation }
        let counts = control.contents().bindMemory(to: UInt32.self, capacity: 4 * bands)
        for band in 0..<bands { counts[4 * band] = 0; counts[4 * band + 1] = 0; counts[4 * band + 2] = 1; counts[4 * band + 3] = 1 }
        memset(spans.contents(), 0, spans.length)
        guard let buffer = gpu.queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        guard let encoder = buffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        encoder.setTexture(source, index: 0)
        encoder.setTexture(sums.texture, index: 1)
        encoder.setTexture(destination, index: 2)
        encoder.setTexture(flags, index: 3)
        encoder.setBuffer(tables, offset: 0, index: 1)
        encoder.setBuffer(list, offset: 0, index: 3)
        for (band, first) in stride(from: 0, to: height, by: bandRows).enumerated() {
            let rows = min(bandRows, height - first)
            let scratchFirst = max(0, first - halo)
            let scratchRows = min(height, first + rows + halo) - scratchFirst
            p.firstRow = UInt32(first)
            p.scratchFirstRow = UInt32(scratchFirst)
            p.endRow = UInt32(first + rows)
            encoder.setBytes(&p, length: MemoryLayout<Parameters>.stride, index: 0)
            encoder.setBuffer(control, offset: 16 * band, index: 2)
            encoder.setBuffer(spans, offset: 4 * spansPerRow * blocks * band, index: 4)
            encoder.setComputePipelineState(pipelines.flags)
            encoder.dispatchThreadgroups(MTLSize(width: (width + 31) / 32, height: (rows + Self.blockRows - 1) / Self.blockRows, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 32, height: Self.blockRows, depth: 1))
            encoder.setComputePipelineState(pipelines.horizontal)
            encoder.dispatchThreadgroups(MTLSize(width: spansPerRow, height: scratchRows, depth: colours),
                                         threadsPerThreadgroup: MTLSize(width: Self.span, height: 1, depth: 1))
            encoder.setComputePipelineState(pipelines.repair)
            encoder.dispatchThreadgroups(indirectBuffer: control, indirectBufferOffset: 16 * band + 4,
                                         threadsPerThreadgroup: MTLSize(width: Self.repairThreads, height: 1, depth: 1))
        }
        encoder.endEncoding()
        buffer.commit()
        withExtendedLifetime((source, destination, sums, flags, control, spans, list, tables)) { buffer.waitUntilCompleted() }
        if let error = buffer.error { throw error }
    }
}

extension Defringe {
    /// Measure the full-size scene immediately before repair. Only the angle × width histogram leaves the GPU.
    func automaticSettings(for scene: LinearFrame) throws -> LensSettings.Defringe {
        // Stay inside the camera's purple and green tracks, away from blue sky and yellow foliage.
        let purpleAngles = 290..<395, greenAngles = 150..<225
        var angles = SIMD4<Float>(Float(purpleAngles.lowerBound), Float(purpleAngles.upperBound),
                                  Float(greenAngles.lowerBound), Float(greenAngles.upperBound))
        let stride = 9, bins = 360 * stride
        guard let counts = gpu.device.makeBuffer(length: bins * MemoryLayout<UInt32>.stride, options: .storageModeShared)
        else { throw GPUError.textureAllocation }
        memset(counts.contents(), 0, counts.length)
        guard let buffer = gpu.queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        guard let encoder = buffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        encoder.setComputePipelineState(pipelines.measure)
        encoder.setTexture(scene.texture, index: 0)
        encoder.setBuffer(counts, offset: 0, index: 0)
        encoder.setBytes(&angles, length: MemoryLayout.size(ofValue: angles), index: 1)
        encoder.dispatchPixels(pipelines.measure, width: scene.width, height: scene.height)
        encoder.endEncoding()
        buffer.commit()
        withExtendedLifetime(scene) { buffer.waitUntilCompleted() }
        if let error = buffer.error { throw error }
        defer { withExtendedLifetime(counts) {} }
        let histogram = counts.contents().bindMemory(to: UInt32.self, capacity: bins)
        func band(_ track: HueTrack, angles: Range<Int>, fallback: ClosedRange<Float>) -> (Float, ClosedRange<Float>) {
            var population = 0
            var widths = [Int](repeating: 0, count: stride)
            var hues = [Int](repeating: 0, count: 101)
            for angle in angles {
                let bin = (angle % 360) * stride
                let hue = Int(track.coordinate(of: Float(angle) + 0.5).rounded())
                population += Int(histogram[bin])
                for w in 1..<stride {
                    let count = Int(histogram[bin + w])
                    widths[w] += count
                    hues[hue] += count
                }
            }
            // Require about 550 edge pixels at 33 MP and at least 0.4% of this colour on
            // rims. The latter keeps grass and coloured lighting from dominating the repair.
            let total = hues.reduce(0, +)
            guard total >= max(24, scene.width * scene.height / 60_000), total * 250 >= population else { return (0, fallback) }
            func percentile(_ counts: [Int], _ percent: Int) -> Int {
                var cumulative = 0
                for (i, count) in counts.enumerated() {
                    cumulative += count
                    if cumulative * 100 >= total * percent { return i }
                }
                return counts.count - 1
            }
            // The weaker sides of a rim vary more in hue than its peak. Widen the
            // central 90% by a third on each side and reach one pixel past the stripe.
            let low = percentile(hues, 5), high = percentile(hues, 95)
            let pad = max(Int(LensSettings.Defringe.minimumHueWidth) / 2, (high - low) / 3)
            return (Float(percentile(widths, 75) + 1), Float(low - pad)...Float(high + pad))
        }
        let purple = band(.purple, angles: purpleAngles, fallback: LensSettings.Defringe.default.purpleHue)
        let green = band(.green, angles: greenAngles, fallback: LensSettings.Defringe.default.greenHue)
        return try LensSettings.Defringe(purpleAmount: purple.0, purpleHue: purple.1, greenAmount: green.0, greenHue: green.1)
    }
}

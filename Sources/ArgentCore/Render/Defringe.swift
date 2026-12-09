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
        public func coordinate(of angle: Float) -> Float {
            var a = angle.truncatingRemainder(dividingBy: 360)
            if a < 0 { a += 360 }
            // Pick the turn nearest the track's midpoint, including the gap beyond its ends.
            if a < (knots[0] + knots[20]) / 2 - 180 { a += 360 }
            let i = min(max((0..<20).last(where: { knots[$0] <= a }) ?? 0, 0), 19)
            return Float(i * 5) + 5 * (a - knots[i]) / (knots[i + 1] - knots[i])
        }
        public func score(angle: Float, low: Float, high: Float) -> Float {
            var a = angle.truncatingRemainder(dividingBy: 360)
            if a < 0 { a += 360 }
            let x = a / 5
            let i = Int(x)
            let k = strength[i] + (strength[(i + 1) % 72] - strength[i]) * (x - Float(i))
            let t = coordinate(of: a)
            let f = Self.feather
            return k * min(max((t - low + f) / f, 0), 1) * min(max((high + f - t) / f, 0), 1)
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
        let flags: MTLComputePipelineState, flagsBoth: MTLComputePipelineState
        let horizontal: MTLComputePipelineState, horizontalBoth: MTLComputePipelineState
        let repair: MTLComputePipelineState
    }

    private static let pipelineLock = NSLock()
    nonisolated(unsafe) private static var cachedPipelines: [ObjectIdentifier: Pipelines] = [:]
    // The kernels' 8-row flag blocks, the horizontal pass's columns per threadgroup, the repair's threads per threadgroup (as the
    // flags pass counts its groups), and the reach of the widest amount at full size.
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
        var endRow: UInt32 = 0, scratchEndRow: UInt32 = 0, blockOffset: UInt32 = 0, layerRows: UInt32 = 0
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
            let made = Pipelines(flags: try pipeline("defringe_flags"), flagsBoth: try pipeline("defringe_flags_both"),
                                 horizontal: try pipeline("defringe_horizontal"),
                                 horizontalBoth: try pipeline("defringe_horizontal_both"), repair: try pipeline("defringe_repair"))
            Self.cachedPipelines[key] = made
            return made
        }
        // Each track's knots and strengths, then for each track and whole degree of its turn (0 to 720) how many of knots 1 to 19
        // lie at or below it: the knot below an angle is that one or, within the angle's degree, the next.
        func index(_ track: HueTrack) -> [Float] {
            (0...720).map { degree in Float((1...19).filter { track.knots[$0] <= Float(degree) }.count) }
        }
        let values =
            HueTrack.purple.knots + HueTrack.purple.strength + HueTrack.green.knots
            + HueTrack.green.strength + index(.purple) + index(.green)
        guard
            let buffer = values.withUnsafeBytes({
                device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
            })
        else { throw GPUError.textureAllocation }
        tables = buffer
        self.gpu = gpu
    }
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
            greenHigh: parameters.green?.hueHigh ?? 0)
        let colours = p.purpleRadius > 0 && p.greenRadius > 0 ? 2 : 1
        let halo = Int(ceil(max(p.purpleRadius, p.greenRadius)))
        // A listed block packs its column and block into 16 bits each.
        precondition(source.width <= 1 << 16 && bandRows <= 1 << 19)
        let width = source.width, height = source.height
        // The scratch comes from the pool, a band's rows and the reach of the widest amount either side whatever the amounts, so a
        // slider's drag reuses one pair: each band's horizontal sums in a layer of rows, and the bands' weights.
        let layerRows = min(height, bandRows + 2 * max(halo, Self.widestReach))
        let blocks = (min(height, bandRows) + Self.blockRows - 1) / Self.blockRows
        let sums = try gpu.texturePool.acquire(width: width, height: layerRows * colours, pixelFormat: .rgba32Float)
        let weights = try gpu.texturePool.acquire(width: width, height: layerRows, pixelFormat: .rg32Float)
        let flagsDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Uint, width: width, height: blocks, mipmapped: false)
        flagsDescriptor.storageMode = .private
        flagsDescriptor.usage = [.shaderRead, .shaderWrite]
        guard let flags = gpu.device.makeTexture(descriptor: flagsDescriptor) else { throw GPUError.textureAllocation }
        p.layerRows = UInt32(layerRows)
        let bands = (height + bandRows - 1) / bandRows
        let donorBytes = ((Self.span + 2 * halo) * MemoryLayout<SIMD3<Float>>.stride + 15) / 16 * 16
        // Per band of rows, the repair's listed blocks and its threadgroups (with the dispatch's other two sizes, 1), counted by the
        // flags pass from zero.
        guard let control = gpu.device.makeBuffer(length: 16 * bands, options: .storageModeShared),
              let list = gpu.device.makeBuffer(length: 4 * width * blocks, options: .storageModePrivate)
        else { throw GPUError.textureAllocation }
        let counts = control.contents().bindMemory(to: UInt32.self, capacity: 4 * bands)
        for band in 0..<bands { counts[4 * band] = 0; counts[4 * band + 1] = 0; counts[4 * band + 2] = 1; counts[4 * band + 3] = 1 }
        guard let buffer = gpu.queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        guard let encoder = buffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        encoder.setTexture(source, index: 0)
        encoder.setTexture(sums.texture, index: 1)
        encoder.setTexture(destination, index: 2)
        encoder.setTexture(flags, index: 3)
        encoder.setTexture(weights.texture, index: 4)
        encoder.setBuffer(tables, offset: 0, index: 1)
        encoder.setBuffer(list, offset: 0, index: 3)
        for (band, first) in stride(from: 0, to: height, by: bandRows).enumerated() {
            let rows = min(bandRows, height - first)
            let scratchFirst = max(0, first - halo)
            let scratchEnd = min(height, first + rows + halo)
            p.firstRow = UInt32(first)
            p.scratchFirstRow = UInt32(scratchFirst)
            p.endRow = UInt32(first + rows)
            p.scratchEndRow = UInt32(scratchEnd)
            p.blockOffset = UInt32((first - scratchFirst + Self.blockRows - 1) / Self.blockRows)
            encoder.setBytes(&p, length: MemoryLayout<Parameters>.stride, index: 0)
            encoder.setBuffer(control, offset: 16 * band, index: 2)
            encoder.setComputePipelineState(colours == 2 ? pipelines.flagsBoth : pipelines.flags)
            let flagBlocks = Int(p.blockOffset) + (scratchEnd - first + Self.blockRows - 1) / Self.blockRows
            encoder.dispatchThreadgroups(MTLSize(width: (width + 31) / 32, height: flagBlocks, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 32, height: Self.blockRows, depth: 1))
            encoder.setComputePipelineState(colours == 2 ? pipelines.horizontalBoth : pipelines.horizontal)
            for index in 0..<colours { encoder.setThreadgroupMemoryLength(donorBytes, index: index) }
            encoder.dispatchThreadgroups(MTLSize(width: (width + Self.span - 1) / Self.span, height: scratchEnd - scratchFirst, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: Self.span, height: 1, depth: 1))
            encoder.setComputePipelineState(pipelines.repair)
            encoder.dispatchThreadgroups(indirectBuffer: control, indirectBufferOffset: 16 * band + 4,
                                         threadsPerThreadgroup: MTLSize(width: Self.repairThreads, height: 1, depth: 1))
        }
        encoder.endEncoding()
        buffer.commit()
        withExtendedLifetime((source, destination, sums, weights, flags, control, list, tables)) { buffer.waitUntilCompleted() }
        if let error = buffer.error { throw error }
    }
}

import CoreGraphics
import CryptoKit
import Foundation
import Metal

/// One pixel path, always: an 8-bit `CGImage`, tagged sRGB as `argent-spike` tags its neutral prints, which are what R2, R4, S1b,
/// S3, S4 and S5 measured with. Vision's results move slightly with the path (a linear half-float image changes its bytes, R2), and
/// S5's water gate (0.03) was set on these prints at 2560 pixels. Not `FilmPreviews.frameNeutral`, which shows scene light as display
/// light and clips 2.47 stops over mid-gray: skies clip there.
public struct MaskInputPicture: @unchecked Sendable {
    /// The longer side, in pixels: Vision's measured input size (R2, S3) and the size S5's gate was set at.
    public static let longSide = 2560
    public static let kind = "neutral-print"
    public static let bytesPerPixel = 4

    public let image: CGImage
    public let width: Int
    public let height: Int
    public let source: Source
    public let modelContents: [Int: [UInt8]]
    public static let modelSides = [SkyModelRunner.side, EomtModelRunner.side]
    public let medianLuminance: Float?
    private let pixels: CFData

    public struct Source: Sendable, Equatable, Codable {
        public var decodeWidth: Int
        public var decodeHeight: Int
        public var decoderVersion: String
        public var pinsVersion: String?
        public var pinsDecoderVersion: String?
        public var decodeScale: Float
        public var pictureWidth: Int
        public var pictureHeight: Int
        public var lensCorrection: Bool
        public var geometry: LensGeometry?

        public init(decodeWidth: Int, decodeHeight: Int, decoderVersion: String, pinsVersion: String?, pinsDecoderVersion: String?,
                    decodeScale: Float, pictureWidth: Int? = nil, pictureHeight: Int? = nil, lensCorrection: Bool = true, geometry: LensGeometry? = nil) {
            self.decodeWidth = decodeWidth; self.decodeHeight = decodeHeight; self.decoderVersion = decoderVersion
            self.pinsVersion = pinsVersion; self.pinsDecoderVersion = pinsDecoderVersion; self.decodeScale = decodeScale
            let scale = max(decodeScale, .leastNonzeroMagnitude)
            self.pictureWidth = pictureWidth ?? Int((Float(decodeWidth) / scale).rounded())
            self.pictureHeight = pictureHeight ?? Int((Float(decodeHeight) / scale).rounded())
            self.lensCorrection = lensCorrection
            self.geometry = geometry
        }
    }

    init(pixels: CFData, width: Int, height: Int, source: Source, modelContents: [Int: [UInt8]] = [:], medianLuminance: Float? = nil) throws {
        guard let provider = CGDataProvider(data: pixels),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8 * Self.bytesPerPixel,
                                  bytesPerRow: width * Self.bytesPerPixel, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw MaskInputError.imageCreation }
        self.image = image
        self.width = width
        self.height = height
        self.source = source
        self.pixels = pixels
        self.modelContents = modelContents
        self.medianLuminance = medianLuminance
    }

    public var byteCount: Int { width * height * Self.bytesPerPixel + modelContents.values.reduce(0) { $0 + $1.count } }

    public func withPixels<R>(_ body: (UnsafeRawBufferPointer, Int) throws -> R) rethrows -> R {
        try body(UnsafeRawBufferPointer(start: CFDataGetBytePtr(pixels), count: CFDataGetLength(pixels)), width * Self.bytesPerPixel)
    }

    public func withPixelsAsync<R>(_ body: (UnsafeRawBufferPointer, Int) async throws -> R) async rethrows -> R {
        let pixels = self.pixels
        let result = try await body(UnsafeRawBufferPointer(start: CFDataGetBytePtr(pixels), count: CFDataGetLength(pixels)), width * Self.bytesPerPixel)
        withExtendedLifetime(pixels) {}
        return result
    }

    public var digest: String {
        withPixels { bytes, rowBytes in
            var hash = SHA256()
            var row = [UInt8](repeating: 0, count: width * 3)
            for y in 0..<height {
                for x in 0..<width {
                    let s = y * rowBytes + x * Self.bytesPerPixel
                    row[x * 3] = bytes[s]; row[x * 3 + 1] = bytes[s + 1]; row[x * 3 + 2] = bytes[s + 2]
                }
                hash.update(data: row)
            }
            return hash.finalize().map { String(format: "%02x", $0) }.joined()
        }
    }

    public func provenance(sourceSHA256: String) -> RasterProvenance.Input {
        RasterProvenance.Input(kind: Self.kind, decoderVersion: source.pinsDecoderVersion ?? source.decoderVersion,
                               pinsVersion: source.pinsVersion, width: width, height: height, colorSpace: "sRGB",
                               sourceSHA256: sourceSHA256)
    }

    public static func size(decodeWidth width: Int, decodeHeight height: Int) -> (width: Int, height: Int) {
        let long = max(width, height)
        guard long > longSide else { return (width, height) }
        return AreaResize.size(width: width, height: height, scale: Double(longSide) / Double(long))
    }

    public static func canBeMade(fromDecodeLongSide decodeLongSide: Int, scale: Float) -> Bool {
        decodeLongSide >= longSide || scale >= 1
    }
}

public enum MaskInputError: Error, CustomStringConvertible, Equatable {
    case decodeTooSmall(longSide: Int)
    case imageCreation

    public var description: String {
        switch self {
        case .decodeTooSmall(let side):
            return "a decode \(side) pixels long is too small for the mask input picture (\(MaskInputPicture.longSide)); decode the frame larger"
        case .imageCreation: return "could not make the mask input picture's image"
        }
    }
}

public final class MaskInputPictureMaker {
    /// Compiled without fast math and without contraction: a stored seed is known by the digest of these codes, and the low light
    /// rule by the bits of this luminance, so the GPU owes the very float each operation gives a CPU.
    private static let librarySource = """
    #include <metal_stdlib>
    using namespace metal;
    #pragma METAL fp contract(off)

    // A decode's rows run bottom up, a picture's top down. `channels` bytes a pixel: a fourth is the opaque one.
    kernel void mask_input_codes(texture2d<half, access::read> source [[texture(0)]],
                                 device uchar* out [[buffer(0)]],
                                 constant uint& channels [[buffer(1)]],
                                 uint2 gid [[thread_position_in_grid]]) {
        uint w = source.get_width(), h = source.get_height();
        float3 v = float3(source.read(uint2(gid.x, h - 1u - gid.y)).rgb) * 255.0f;
        uchar3 code = uchar3(select(clamp(rint(v), 0.0f, 255.0f), float3(0.0f), isnan(v)));
        device uchar* pixel = out + (gid.y * w + gid.x) * channels;
        pixel[0] = code.r; pixel[1] = code.g; pixel[2] = code.b;
        if (channels == 4u) { pixel[3] = 255; }
    }

    // LowLightRule.key of the luminance: floats in order as unsigned integers.
    static inline uint luminance_key(float y) {
        uint bits = as_type<uint>(y);
        return (bits & 0x80000000u) != 0u ? ~bits : bits | 0x80000000u;
    }

    static inline float luminance(texture2d<half, access::read> scene, uint2 gid) {
        float3 v = float3(scene.read(gid).rgb);
        return 0.2627f * v.r + 0.6780f * v.g + 0.0593f * v.b;
    }

    // How many pixels have each upper half of the key, and after those how many are not numbers.
    kernel void mask_input_luminance_coarse(texture2d<half, access::read> scene [[texture(0)]],
                                            device atomic_uint* counts [[buffer(0)]],
                                            uint2 gid [[thread_position_in_grid]]) {
        float y = luminance(scene, gid);
        atomic_fetch_add_explicit(&counts[isnan(y) ? 65536u : luminance_key(y) >> 16], 1u, memory_order_relaxed);
    }

    // The lower half of the key, for the pixels of the two upper halves the median falls in.
    kernel void mask_input_luminance_fine(texture2d<half, access::read> scene [[texture(0)]],
                                          device atomic_uint* counts [[buffer(0)]],
                                          constant uint2& buckets [[buffer(1)]],
                                          uint2 gid [[thread_position_in_grid]]) {
        uint key = luminance_key(luminance(scene, gid));
        if (key >> 16 == buckets.x) { atomic_fetch_add_explicit(&counts[key & 0xFFFFu], 1u, memory_order_relaxed); }
        if (key >> 16 == buckets.y) { atomic_fetch_add_explicit(&counts[65536u + (key & 0xFFFFu)], 1u, memory_order_relaxed); }
    }
    """

    private static let bins = 1 << 16

    private let gpu: GPU
    private let pass: LUTPass
    private let resize: AreaResize
    private let lut: LUT3D
    private let lutTexture: MTLTexture
    private let codes: MTLComputePipelineState
    private let coarse: MTLComputePipelineState
    private let fine: MTLComputePipelineState

    public init(gpu: GPU) throws {
        self.gpu = gpu
        pass = try LUTPass(gpu: gpu)
        resize = try AreaResize(gpu: gpu)
        lut = LUT3D.neutralPrint()
        lutTexture = try lut.makeTexture(device: gpu.device)
        let options = MTLCompileOptions()
        options.mathMode = .safe
        let library = try gpu.device.makeLibrary(source: Self.librarySource, options: options)
        func pipeline(_ name: String) throws -> MTLComputePipelineState {
            guard let function = library.makeFunction(name: name) else { throw GPUError.shaderFunctionMissing(name) }
            return try gpu.device.makeComputePipelineState(function: function)
        }
        codes = try pipeline("mask_input_codes")
        coarse = try pipeline("mask_input_luminance_coarse")
        fine = try pipeline("mask_input_luminance_fine")
    }

    public func make(from frame: LinearFrame) throws -> MaskInputPicture {
        let (w, h) = (frame.width, frame.height)
        guard MaskInputPicture.canBeMade(fromDecodeLongSide: max(w, h), scale: frame.scale) else {
            throw MaskInputError.decodeTooSmall(longSide: max(w, h))
        }
        let size = MaskInputPicture.size(decodeWidth: w, decodeHeight: h)
        let printed = try gpu.texturePool.acquire(width: w, height: h)
        let small = (size.width, size.height) == (w, h) ? nil : try gpu.texturePool.acquire(width: size.width, height: size.height)
        let layouts = MaskInputPicture.modelSides.map { ModelSquareLayout(side: $0, width: size.width, height: size.height) }
        let contents = try layouts.map { try gpu.texturePool.acquire(width: $0.contentWidth, height: $0.contentHeight) }
        let pixels = try buffer(size.width * size.height * MaskInputPicture.bytesPerPixel)
        let contentCodes = try layouts.map { try buffer($0.contentWidth * $0.contentHeight * 3) }
        let counts = try clearedCounts(Self.bins + 1)
        try run { commandBuffer in
            try pass.encode(input: frame.texture, output: printed.texture, lut: lutTexture, params: lut.params, into: commandBuffer)
            if let small { try resize.encode(printed.texture, to: small.texture, into: commandBuffer) }
            for content in contents { try resize.encode(printed.texture, to: content.texture, into: commandBuffer) }
            try encodeCodes(of: small?.texture ?? printed.texture, channels: MaskInputPicture.bytesPerPixel, to: pixels, into: commandBuffer)
            for (content, codes) in zip(contents, contentCodes) { try encodeCodes(of: content.texture, channels: 3, to: codes, into: commandBuffer) }
            try encodeCoarse(of: frame.texture, to: counts, into: commandBuffer)
        }
        withExtendedLifetime((printed, small, contents)) {}
        var modelContents: [Int: [UInt8]] = [:]
        for (layout, codes) in zip(layouts, contentCodes) {
            modelContents[layout.side] = [UInt8](UnsafeRawBufferPointer(start: codes.contents(), count: codes.length))
        }
        let median = try medianLuminance(of: frame.texture, coarse: counts)
        let source = MaskInputPicture.Source(decodeWidth: w, decodeHeight: h, decoderVersion: frame.decoderVersion,
                                             pinsVersion: frame.pins?.version, pinsDecoderVersion: frame.pins?.decoderVersion,
                                             decodeScale: frame.scale, pictureWidth: frame.picture?.width,
                                             pictureHeight: frame.picture?.height, lensCorrection: frame.pins?.lensCorrection ?? true, geometry: frame.lens?.geometry)
        // The picture is the buffer the GPU wrote, kept as long as anything holds its data.
        nonisolated(unsafe) let written = pixels
        let data = Data(bytesNoCopy: pixels.contents(), count: pixels.length, deallocator: .custom { _, _ in _ = written })
        return try MaskInputPicture(pixels: data as CFData, width: size.width, height: size.height, source: source, modelContents: modelContents,
                                    medianLuminance: median)
    }

    /// `LowLightRule.median` of the decode's luminance, by the same two counts, taken where the decode is.
    func medianLuminance(of texture: MTLTexture) throws -> Float? {
        let counts = try clearedCounts(Self.bins + 1)
        try run { try encodeCoarse(of: texture, to: counts, into: $0) }
        return try medianLuminance(of: texture, coarse: counts)
    }

    private func medianLuminance(of texture: MTLTexture, coarse counts: MTLBuffer) throws -> Float? {
        let total = texture.width * texture.height
        let upper = UnsafeBufferPointer(start: counts.contents().bindMemory(to: UInt32.self, capacity: Self.bins + 1), count: Self.bins + 1)
        guard total > 0, upper[Self.bins] == 0 else { return nil }
        let ranks = (low: total % 2 == 1 ? total / 2 : total / 2 - 1, high: total / 2)
        let low = Self.place(ranks.low, in: upper), high = Self.place(ranks.high, in: upper)
        let fineCounts = try clearedCounts(2 * Self.bins)
        try run { commandBuffer in
            var buckets = SIMD2(UInt32(low.index), UInt32(high.index))
            try dispatch(fine, over: texture, into: commandBuffer) { encoder in
                encoder.setBuffer(fineCounts, offset: 0, index: 0)
                encoder.setBytes(&buckets, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 1)
            }
        }
        let lower = UnsafeBufferPointer(start: fineCounts.contents().bindMemory(to: UInt32.self, capacity: 2 * Self.bins), count: 2 * Self.bins)
        func value(_ bucket: Int, _ within: Int, _ half: Int) -> Float {
            let place = Self.place(within, in: UnsafeBufferPointer(rebasing: lower[(half * Self.bins)..<((half + 1) * Self.bins)]))
            return LowLightRule.value(UInt32(bucket) << 16 | UInt32(place.index))
        }
        let above = value(high.index, high.within, 1)
        let median = total % 2 == 1 ? above : (value(low.index, low.within, 0) + above) / 2
        withExtendedLifetime((counts, fineCounts)) {}
        return median.isFinite ? median : nil
    }

    private static func place(_ rank: Int, in counts: UnsafeBufferPointer<UInt32>) -> (index: Int, within: Int) {
        var before = 0
        for index in 0..<bins {
            let count = Int(counts[index])
            if rank < before + count { return (index, rank - before) }
            before += count
        }
        preconditionFailure("a rank past the pixels counted")
    }

    func encodeCodes(of texture: MTLTexture, channels: Int, to codes: MTLBuffer, into commandBuffer: MTLCommandBuffer) throws {
        var channels = UInt32(channels)
        try dispatch(self.codes, over: texture, into: commandBuffer) { encoder in
            encoder.setBuffer(codes, offset: 0, index: 0)
            encoder.setBytes(&channels, length: MemoryLayout<UInt32>.stride, index: 1)
        }
    }

    private func encodeCoarse(of texture: MTLTexture, to counts: MTLBuffer, into commandBuffer: MTLCommandBuffer) throws {
        try dispatch(coarse, over: texture, into: commandBuffer) { $0.setBuffer(counts, offset: 0, index: 0) }
    }

    private func dispatch(_ pipeline: MTLComputePipelineState, over texture: MTLTexture, into commandBuffer: MTLCommandBuffer,
                          _ bind: (MTLComputeCommandEncoder) -> Void) throws {
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(texture, index: 0)
        bind(encoder)
        encoder.dispatchPixels(pipeline, width: texture.width, height: texture.height)
        encoder.endEncoding()
    }

    func run(_ encode: (MTLCommandBuffer) throws -> Void) throws {
        guard let commandBuffer = gpu.queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        try encode(commandBuffer)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let error = commandBuffer.error { throw error }
    }

    private func clearedCounts(_ count: Int) throws -> MTLBuffer {
        let counts = try buffer(count * MemoryLayout<UInt32>.stride)
        memset(counts.contents(), 0, counts.length)
        return counts
    }

    func buffer(_ length: Int) throws -> MTLBuffer {
        guard let made = gpu.device.makeBuffer(length: length, options: .storageModeShared) else { throw GPUError.textureAllocation }
        return made
    }
}

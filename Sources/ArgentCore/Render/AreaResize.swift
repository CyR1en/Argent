import Foundation
import Metal

/// Resizes a picture down by area: the source mapped exactly onto the output, each output
/// pixel the mean of the source area it covers, with the pixels its edges cut through
/// weighted by the share of them inside. In linear light that is what a smaller sensor would
/// have collected, so it never rings beside an edge, keeps a flat field and the picture's mean,
/// and keeps grain's statistics: a long-edge develop and a full-size one match at the same
/// print size (docs/SPEC.md). Core Image's Lanczos, which it replaces, dipped the chart's dark
/// frame from L* 20 to 1 beside a white patch at 2048 pixels (docs/M3-auto.md, section 9).
public final class AreaResize {
    private struct PrivatePipelines {
        let columns: MTLComputePipelineState
        let fast1Pass: MTLComputePipelineState
        let passH: MTLComputePipelineState
        let passV: MTLComputePipelineState
    }

    private static let privateLibrarySource = """
    #include <metal_stdlib>
    using namespace metal;

    // 1-pass area resize with peeled edge weights (exact same float4 sum order as area_resize).
    kernel void area_resize_fast(texture2d<float, access::read> source [[texture(0)]],
                                 texture2d<half, access::write> out [[texture(1)]],
                                 uint2 gid [[thread_position_in_grid]]) {
        uint ow = out.get_width(), oh = out.get_height();
        if (gid.x >= ow || gid.y >= oh) { return; }
        uint sw = source.get_width(), sh = source.get_height();
        uint x0 = gid.x * sw, x1 = x0 + sw, y0 = gid.y * sh, y1 = y0 + sh;
        uint ix0 = x0 / ow, ix1 = min((x1 + ow - 1u) / ow, sw);
        uint iy0 = y0 / oh, iy1 = min((y1 + oh - 1u) / oh, sh);
        float wFullX = float(ow);
        float wxFirst = float(min((ix0 + 1u) * ow, x1) - x0);
        float wxLast = float(x1 - (ix1 - 1u) * ow);
        float wFullY = float(oh);
        float4 sum = float4(0.0f);
        for (uint y = iy0; y < iy1; y++) {
            float wy = (y == iy0) ? float(min((y + 1u) * oh, y1) - y0)
                                  : ((y + 1u == iy1) ? float(y1 - y * oh) : wFullY);
            float4 row = wxFirst * source.read(uint2(ix0, y));
            if (ix0 + 1u < ix1) {
                for (uint x = ix0 + 1u; x + 1u < ix1; x++) {
                    row = fma(wFullX, source.read(uint2(x, y)), row);
                }
                row = fma(wxLast, source.read(uint2(ix1 - 1u, y)), row);
            }
            sum = fma(wy, row, sum);
        }
        out.write(half4(sum / (float(sw) * float(sh))), gid);
    }

    // n / d for a divisor the whole dispatch shares and `inverse`, its reciprocal: the float quotient, within one of the quotient
    // while that is under 2^22 (a coordinate here), then put right, as the GPU's integer division is long.
    static inline uint area_divide(uint n, uint d, float inverse) {
        uint q = uint(float(n) * inverse);
        q -= q * d > n ? 1u : 0u;
        q += (q + 1u) * d <= n ? 1u : 0u;
        return q;
    }

    // area_resize_fast for a half-float source under 4 times smaller on each side, a thread a column of `rows` output pixels: each
    // source row's sum across the column read unrolled (at most 5 pixels), the one two pixels share summed once, and each pixel
    // summed in the same order and the same operations, so the same bits.
    kernel void area_resize_columns(texture2d<half, access::read> source [[texture(0)]],
                                    texture2d<half, access::write> out [[texture(1)]],
                                    constant uint& rows [[buffer(0)]],
                                    uint2 gid [[thread_position_in_grid]]) {
        uint ow = out.get_width(), oh = out.get_height();
        uint first = gid.y * rows;
        if (gid.x >= ow || first >= oh) { return; }
        uint end = min(first + rows, oh);
        uint sw = source.get_width(), sh = source.get_height();
        float iw = 1.0f / float(ow), ih = 1.0f / float(oh);
        uint x0 = gid.x * sw, x1 = x0 + sw;
        uint ix0 = area_divide(x0, ow, iw), ix1 = min(area_divide(x1 + ow - 1u, ow, iw), sw);
        uint nx = ix1 - ix0;
        float wFullX = float(ow);
        float wxFirst = float(min((ix0 + 1u) * ow, x1) - x0);
        float wxLast = float(x1 - (ix1 - 1u) * ow);
        float w1 = nx == 2u ? wxLast : wFullX, w2 = nx == 3u ? wxLast : wFullX, w3 = nx == 4u ? wxLast : wFullX;
        uint c1 = min(ix0 + 1u, sw - 1u), c2 = min(ix0 + 2u, sw - 1u), c3 = min(ix0 + 3u, sw - 1u), c4 = min(ix0 + 4u, sw - 1u);
        float wFullY = float(oh);
        float4 carried = float4(0.0f);
        uint carriedRow = 0xFFFFFFFFu;
        for (uint j = first; j < end; j++) {
            uint y0 = j * sh, y1 = y0 + sh;
            uint iy0 = area_divide(y0, oh, ih), iy1 = min(area_divide(y1 + oh - 1u, oh, ih), sh);
            float4 sum = float4(0.0f), row = float4(0.0f);
            for (uint y = iy0; y < iy1; y++) {
                if (y == carriedRow) {
                    row = carried;
                } else {
                    half4 v0 = source.read(uint2(ix0, y)), v1 = source.read(uint2(c1, y)), v2 = source.read(uint2(c2, y));
                    half4 v3 = nx > 3u ? source.read(uint2(c3, y)) : half4(0.0h);
                    half4 v4 = nx > 4u ? source.read(uint2(c4, y)) : half4(0.0h);
                    row = wxFirst * float4(v0);
                    if (nx > 1u) { row = fma(w1, float4(v1), row); }
                    if (nx > 2u) { row = fma(w2, float4(v2), row); }
                    if (nx > 3u) { row = fma(w3, float4(v3), row); }
                    if (nx > 4u) { row = fma(wxLast, float4(v4), row); }
                }
                float wy = (y == iy0) ? float(min((y + 1u) * oh, y1) - y0)
                                      : ((y + 1u == iy1) ? float(y1 - y * oh) : wFullY);
                sum = fma(wy, row, sum);
            }
            carried = row;
            carriedRow = iy1 - 1u;
            out.write(half4(sum / (float(sw) * float(sh))), uint2(gid.x, j));
        }
    }

    // Separable horizontal pass: sw x sh -> ow x sh (rgba32Float exact unnormalized row sum).
    kernel void area_resize_h(texture2d<float, access::read> source [[texture(0)]],
                              texture2d<float, access::write> out [[texture(1)]],
                              uint2 gid [[thread_position_in_grid]]) {
        uint ow = out.get_width(), sh = out.get_height();
        if (gid.x >= ow || gid.y >= sh) { return; }
        uint sw = source.get_width();
        uint x0 = gid.x * sw, x1 = x0 + sw;
        uint ix0 = x0 / ow, ix1 = min((x1 + ow - 1u) / ow, sw);
        float wFullX = float(ow);
        float wxFirst = float(min((ix0 + 1u) * ow, x1) - x0);
        float4 row = wxFirst * source.read(uint2(ix0, gid.y));
        if (ix0 + 1u < ix1) {
            for (uint x = ix0 + 1u; x + 1u < ix1; x++) {
                row = fma(wFullX, source.read(uint2(x, gid.y)), row);
            }
            float wxLast = float(x1 - (ix1 - 1u) * ow);
            row = fma(wxLast, source.read(uint2(ix1 - 1u, gid.y)), row);
        }
        out.write(row, gid);
    }

    // Separable vertical pass: ow x sh (rgba32Float) -> ow x oh (rgba16Float), exact bit-for-bit with area_resize.
    kernel void area_resize_v(texture2d<float, access::read> mid [[texture(0)]],
                              texture2d<half, access::write> out [[texture(1)]],
                              constant uint &sw [[buffer(0)]],
                              uint2 gid [[thread_position_in_grid]]) {
        uint ow = out.get_width(), oh = out.get_height();
        if (gid.x >= ow || gid.y >= oh) { return; }
        uint sh = mid.get_height();
        uint y0 = gid.y * sh, y1 = y0 + sh;
        uint iy0 = y0 / oh, iy1 = min((y1 + oh - 1u) / oh, sh);
        float wFullY = float(oh);
        float wyFirst = float(min((iy0 + 1u) * oh, y1) - y0);
        float4 sum = wyFirst * mid.read(uint2(gid.x, iy0));
        if (iy0 + 1u < iy1) {
            for (uint y = iy0 + 1u; y + 1u < iy1; y++) {
                sum = fma(wFullY, mid.read(uint2(gid.x, y)), sum);
            }
            float wyLast = float(y1 - (iy1 - 1u) * oh);
            sum = fma(wyLast, mid.read(uint2(gid.x, iy1 - 1u)), sum);
        }
        out.write(half4(sum / (float(sw) * float(sh))), gid);
    }
    """

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cachedByDevice: [ObjectIdentifier: PrivatePipelines] = [:]

    private let gpu: GPU
    private let columnsPipeline: MTLComputePipelineState
    private let fastPipeline: MTLComputePipelineState
    private let passHPipeline: MTLComputePipelineState
    private let passVPipeline: MTLComputePipelineState
    private let addPipeline: MTLComputePipelineState
    private let finishPipeline: MTLComputePipelineState

    /// Builds the pipelines; call it on one thread, as the shader library is not thread-safe.
    public init(gpu: GPU) throws {
        self.gpu = gpu
        let library = try gpu.shaderLibrary()
        func pipeline(_ name: String) throws -> MTLComputePipelineState {
            guard let function = library.makeFunction(name: name) else { throw GPUError.shaderFunctionMissing(name) }
            return try gpu.device.makeComputePipelineState(function: function)
        }
        addPipeline = try pipeline("area_resize_add")
        finishPipeline = try pipeline("area_resize_finish")

        let key = ObjectIdentifier(gpu.device)
        let priv = try Self.cacheLock.withLock {
            if let existing = Self.cachedByDevice[key] { return existing }
            let privLib = try gpu.device.makeLibrary(source: Self.privateLibrarySource, options: nil)
            func make(_ name: String) throws -> MTLComputePipelineState {
                guard let fn = privLib.makeFunction(name: name) else { throw GPUError.shaderFunctionMissing(name) }
                return try gpu.device.makeComputePipelineState(function: fn)
            }
            let made = PrivatePipelines(columns: try make("area_resize_columns"), fast1Pass: try make("area_resize_fast"),
                                        passH: try make("area_resize_h"),
                                        passV: try make("area_resize_v"))
            Self.cachedByDevice[key] = made
            return made
        }
        columnsPipeline = priv.columns
        fastPipeline = priv.fast1Pass
        passHPipeline = priv.passH
        passVPipeline = priv.passV
    }

    /// The size a `width` by `height` picture comes to at `scale`: each side rounded, at least
    /// a pixel, so a long edge scaled to `n` pixels is exactly `n`.
    public static func size(width: Int, height: Int, scale: Double) -> (width: Int, height: Int) {
        (max(1, Int((Double(width) * scale).rounded())), max(1, Int((Double(height) * scale).rounded())))
    }

    /// Resizes `input` onto all of `output`, which should be no larger on either side.
    public func encode(_ input: MTLTexture, to output: MTLTexture, into commandBuffer: MTLCommandBuffer) throws {
        let sw = input.width, sh = input.height, ow = output.width, oh = output.height
        // Use 2-pass separable when the per-output-pixel area footprint is large enough to beat intermediate bandwidth.
        let useSeparable = sw > ow && sh > oh && (sw * sh) >= 16 * (ow * oh)
        if useSeparable {
            let mid = try gpu.texturePool.acquire(width: ow, height: sh, pixelFormat: .rgba32Float)
            nonisolated(unsafe) let keepMid = mid
            commandBuffer.addCompletedHandler { _ in _ = keepMid }
            guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
            encoder.setComputePipelineState(passHPipeline)
            encoder.setTexture(input, index: 0)
            encoder.setTexture(mid.texture, index: 1)
            encoder.dispatchThreads(MTLSize(width: ow, height: sh, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            var sourceWidth = UInt32(sw)
            encoder.setComputePipelineState(passVPipeline)
            encoder.setTexture(mid.texture, index: 0)
            encoder.setTexture(output, index: 1)
            encoder.setBytes(&sourceWidth, length: MemoryLayout<UInt32>.stride, index: 0)
            encoder.dispatchThreads(MTLSize(width: ow, height: oh, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            encoder.endEncoding()
        } else if sw < 4 * ow, sh < 4 * oh, input.pixelFormat == .rgba16Float {
            // A thread a column of 8 output pixels (`area_resize_columns`): 2.5 ms down to 0.8 to 1.1 on an M5 Pro, 7008 by 4672
            // to 2190 by 1460 (measured).
            var rows = UInt32(8)
            guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
            encoder.setComputePipelineState(columnsPipeline)
            encoder.setTexture(input, index: 0)
            encoder.setTexture(output, index: 1)
            encoder.setBytes(&rows, length: 4, index: 0)
            encoder.dispatchThreads(MTLSize(width: ow, height: (oh + Int(rows) - 1) / Int(rows), depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 32, height: 4, depth: 1))
            encoder.endEncoding()
        } else {
            guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
            encoder.setComputePipelineState(fastPipeline)
            encoder.setTexture(input, index: 0)
            encoder.setTexture(output, index: 1)
            encoder.dispatchThreads(MTLSize(width: ow, height: oh, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
            encoder.endEncoding()
        }
    }

    /// `texture` resized by `scale` (below 1) into a texture from the pool, `size(...)` pixels,
    /// run now. Keep `texture` alive until this returns.
    public func resized(_ texture: MTLTexture, scale: Double) throws -> PooledTexture {
        let size = Self.size(width: texture.width, height: texture.height, scale: scale)
        let output = try gpu.texturePool.acquire(width: size.width, height: size.height)
        guard let commandBuffer = gpu.queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        try encode(texture, to: output.texture, into: commandBuffer)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let error = commandBuffer.error { throw error }
        return output
    }

    /// A resize of a `sourceWidth` by `sourceHeight` source onto all of `output`, which should be
    /// no larger on either side, fed a piece of the source at a time (`Pieces`).
    public func pieces(sourceWidth: Int, sourceHeight: Int, onto output: MTLTexture) throws -> Pieces {
        try Pieces(gpu: gpu, add: addPipeline, finish: finishPipeline,
                   source: SIMD2(UInt32(sourceWidth), UInt32(sourceHeight)), output: output)
    }

    /// An area resize of a source that is never held whole: `add` each piece of it once, where it
    /// sits in the source, then `finish` writes the output. It holds 16 bytes an output pixel, where
    /// the source would take 8 bytes a source pixel. An output pixel inside one piece comes out as
    /// `encode` makes it; one that pieces share is summed in parts, so it can differ by a step of a
    /// half float (tested). Each call runs now; use it from one thread.
    public final class Pieces {
        private let gpu: GPU
        private let addPipeline: MTLComputePipelineState
        private let finishPipeline: MTLComputePipelineState
        private let source: SIMD2<UInt32>
        private let output: MTLTexture
        /// A float4 an output pixel, in rows.
        private let sums: MTLBuffer

        private struct Piece {
            var origin: SIMD2<UInt32>
            var source: SIMD2<UInt32>
            var output: SIMD2<UInt32>
            var first: SIMD2<UInt32>
        }

        fileprivate init(gpu: GPU, add: MTLComputePipelineState, finish: MTLComputePipelineState,
                         source: SIMD2<UInt32>, output: MTLTexture) throws {
            self.gpu = gpu
            addPipeline = add
            finishPipeline = finish
            self.source = source
            self.output = output
            guard let sums = gpu.device.makeBuffer(length: output.width * output.height * 16, options: .storageModePrivate) else {
                throw GPUError.textureAllocation
            }
            self.sums = sums
            guard let commandBuffer = gpu.queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
            guard let blit = commandBuffer.makeBlitCommandEncoder() else { throw GPUError.noEncoder }
            blit.fill(buffer: sums, range: 0..<sums.length, value: 0)
            blit.endEncoding()
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            if let error = commandBuffer.error { throw error }
        }

        /// Adds `piece`, whose first pixel is the source's (`x`, `y`).
        public func add(_ piece: MTLTexture, x: Int, y: Int) throws {
            let (sw, sh, ow, oh) = (Int(source.x), Int(source.y), output.width, output.height)
            // The output pixels whose footprints the piece reaches, first to last.
            let first = (x: x * ow / sw, y: y * oh / sh)
            let end = (x: min(ow, ((x + piece.width) * ow + sw - 1) / sw), y: min(oh, ((y + piece.height) * oh + sh - 1) / sh))
            guard end.x > first.x, end.y > first.y else { return }
            var parameters = Piece(origin: SIMD2(UInt32(x), UInt32(y)), source: source, output: SIMD2(UInt32(ow), UInt32(oh)),
                                   first: SIMD2(UInt32(first.x), UInt32(first.y)))
            try run { encoder in
                encoder.setComputePipelineState(addPipeline)
                encoder.setTexture(piece, index: 0)
                encoder.setBuffer(sums, offset: 0, index: 0)
                encoder.setBytes(&parameters, length: MemoryLayout<Piece>.stride, index: 1)
                encoder.dispatchPixels(addPipeline, width: end.x - first.x, height: end.y - first.y)
            }
        }

        /// Writes the output from the pieces added.
        public func finish() throws {
            var source = source
            try run { encoder in
                encoder.setComputePipelineState(finishPipeline)
                encoder.setBuffer(sums, offset: 0, index: 0)
                encoder.setBytes(&source, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 1)
                encoder.setTexture(output, index: 0)
                encoder.dispatchPixels(finishPipeline, width: output.width, height: output.height)
            }
        }

        private func run(_ encode: (MTLComputeCommandEncoder) -> Void) throws {
            guard let commandBuffer = gpu.queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
            guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
            encode(encoder)
            encoder.endEncoding()
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            if let error = commandBuffer.error { throw error }
        }
    }
}

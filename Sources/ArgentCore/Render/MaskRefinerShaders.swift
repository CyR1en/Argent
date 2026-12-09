extension ShaderSource {
    /// `MaskRefiner`'s library, compiled the first time a frame has a smart mask, apart from `GPU.shaderLibrary()` (plan section 4, rule 4).
    ///
    /// The guided filter (He and Sun) at the seed's own pitch, R8's pipeline as S3 banded it: the guide frame area-averaged over each seed
    /// pixel in linear light and taken to the refined guide, the products, four boxes, the 3 × 3 solve, one box of the result. Every pass
    /// works on one horizontal band of the seed at a time, carried with 2 r rows of context on each side: the pipeline boxes twice, so a
    /// row's result reads rows up to 2 r away, and with that margin a band's arithmetic is the whole seed's, value for value. The vertical
    /// box clamps against the whole seed's height, as the unbanded pass does, and the last pass writes rows of the whole output. The
    /// boxes are plain sums in a fixed order, not running sums, whose order would depend on where a band starts.
    static let maskRefiner = """
    #include <metal_stdlib>
    using namespace metal;

    \(maskRefinedFunctions)

    // Mirrors MaskRefiner.Band in Swift.
    struct MaskRefineBand {
        uint w, h;          // the seed
        float epsilon;      // the window's guide covariance gets epsilon squared on its diagonal
        int r;              // box radius, in seed pixels
        uint s;             // the seed row a band texture's row 0 holds
        uint rows;          // the band textures' rows that carry data
        uint outRow0;       // the first output row the last pass writes
        uint outRows;       // how many
        uint grid;          // seed pixels a coefficient texel averages on each axis: 1 or 2
        uint outWidth;
        uint outHeight;
        uint unused;
    };

    // A selection's refined coverage at each texel of the slice (tier 1): its coefficients at the texel's uv, dotted with the guide of
    // the guide frame's light there. The guide frame is the slice's size, or smaller, the decode itself, read by the sampler.
    kernel void mask_refine_field(texture2d<float, access::sample> guide [[texture(0)]],
                                  texture2d<float, access::sample> coefficients [[texture(1)]],
                                  texture2d<float, access::write> out [[texture(2)]],
                                  uint2 gid [[thread_position_in_grid]]) {
        uint w = out.get_width(), h = out.get_height();
        if (gid.x >= w || gid.y >= h) { return; }
        constexpr sampler cs(filter::linear, address::clamp_to_edge, coord::normalized);
        float2 uv = (float2(gid) + 0.5f) / float2(w, h);
        out.write(float4(mask_refined(mask_refined_guide(guide.sample(cs, uv).rgb), uv, coefficients)), gid);
    }

    // The guide frame: the untouched decode area-averaged in linear light to the field's size (R8's canonical frame). Each output
    // texel sums the source texels it covers, weighted by the share inside, in one chain from the top left, the same products in
    // the same order in both kernels below, so they agree to the bit. This one reads every source texel once: a threadgroup's
    // outputs share their source tile, staged in threadgroup memory, each thread taking four rows by four columns of it at a time so
    // sixteen reads are in flight; each thread's column weights are computed once. `mask_refine_guide_frame_direct` reads the
    // texels straight from the source, for a ratio whose tile does not fit.
    struct MaskGuideTile {
        uint stride;   // the threadgroup memory's row, in texels
        uint tw;       // the threadgroup's width and height, in output texels
        uint th;
        uint unused;
    };

    kernel void mask_refine_guide_frame(texture2d<half, access::read> source [[texture(0)]],
                                        texture2d<half, access::write> out [[texture(1)]],
                                        constant MaskGuideTile &g [[buffer(0)]],
                                        threadgroup half4 *tile [[threadgroup(0)]],
                                        uint2 gid [[thread_position_in_grid]],
                                        uint2 tid [[thread_position_in_threadgroup]],
                                        uint2 tg [[threadgroup_position_in_grid]]) {
        uint ow = out.get_width(), oh = out.get_height();
        uint sw = source.get_width(), sh = source.get_height();
        uint gx0 = tg.x * g.tw, gy0 = tg.y * g.th;
        uint gx1 = min(gx0 + g.tw, ow), gy1 = min(gy0 + g.th, oh);
        int sx0 = int(floor(float(gx0) * float(sw) / float(ow))), sx1 = min(int(ceil(float(gx1) * float(sw) / float(ow))), int(sw));
        int sy0 = int(floor(float(gy0) * float(sh) / float(oh))), sy1 = min(int(ceil(float(gy1) * float(sh) / float(oh))), int(sh));
        int spanX = sx1 - sx0, spanY = sy1 - sy0;
        int tw = int(g.tw), th = int(g.th), stride = int(g.stride);
        for (int jb = 0; jb < spanY; jb += 4 * th) {
            for (int ib = 0; ib < spanX; ib += 4 * tw) {
                half4 v[4][4];
                for (int j = 0; j < 4; j++) {
                    for (int i = 0; i < 4; i++) {
                        int ty = min(jb + int(tid.y) + j * th, spanY - 1), tx = min(ib + int(tid.x) + i * tw, spanX - 1);
                        v[j][i] = source.read(uint2(uint(sx0 + tx), uint(sy0 + ty)));
                    }
                }
                for (int j = 0; j < 4; j++) {
                    for (int i = 0; i < 4; i++) {
                        int ty = jb + int(tid.y) + j * th, tx = ib + int(tid.x) + i * tw;
                        if (ty < spanY && tx < spanX) { tile[ty * stride + tx] = v[j][i]; }
                    }
                }
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (gid.x >= ow || gid.y >= oh) { return; }
        float fx0 = float(gid.x) * float(sw) / float(ow), fx1 = float(gid.x + 1u) * float(sw) / float(ow);
        float fy0 = float(gid.y) * float(sh) / float(oh), fy1 = float(gid.y + 1u) * float(sh) / float(oh);
        int xs = int(floor(fx0)), xe = min(int(ceil(fx1)), int(sw));
        float3 sum = float3(0.0f);
        float weights = 0.0f;
        if (xe - xs <= 8) {
            float wx[8];
            for (int k = 0; k < 8; k++) { int x = xs + k; wx[k] = min(float(x + 1), fx1) - max(float(x), fx0); }
            for (int y = int(floor(fy0)); y < min(int(ceil(fy1)), int(sh)); y++) {
                float wy = min(float(y + 1), fy1) - max(float(y), fy0);
                threadgroup const half4 *line = tile + (y - sy0) * stride + (xs - sx0);
                for (int k = 0; k < 8; k++) {
                    if (xs + k >= xe) { break; }
                    sum += wx[k] * wy * float3(line[k].rgb);
                    weights += wx[k] * wy;
                }
            }
        } else {
            for (int y = int(floor(fy0)); y < min(int(ceil(fy1)), int(sh)); y++) {
                float wy = min(float(y + 1), fy1) - max(float(y), fy0);
                for (int x = xs; x < xe; x++) {
                    float wx = min(float(x + 1), fx1) - max(float(x), fx0);
                    sum += wx * wy * float3(tile[(y - sy0) * stride + (x - sx0)].rgb);
                    weights += wx * wy;
                }
            }
        }
        out.write(half4(half3(sum / max(weights, 1e-6f)), 1.0h), gid);
    }

    kernel void mask_refine_guide_frame_direct(texture2d<half, access::read> source [[texture(0)]],
                                               texture2d<half, access::write> out [[texture(1)]],
                                               uint2 gid [[thread_position_in_grid]]) {
        uint ow = out.get_width(), oh = out.get_height();
        if (gid.x >= ow || gid.y >= oh) { return; }
        uint sw = source.get_width(), sh = source.get_height();
        float fx0 = float(gid.x) * float(sw) / float(ow), fx1 = float(gid.x + 1u) * float(sw) / float(ow);
        float fy0 = float(gid.y) * float(sh) / float(oh), fy1 = float(gid.y + 1u) * float(sh) / float(oh);
        float3 sum = float3(0.0f);
        float weights = 0.0f;
        for (int y = int(floor(fy0)); y < min(int(ceil(fy1)), int(sh)); y++) {
            float wy = min(float(y + 1), fy1) - max(float(y), fy0);
            for (int x = int(floor(fx0)); x < min(int(ceil(fx1)), int(sw)); x++) {
                float wx = min(float(x + 1), fx1) - max(float(x), fx0);
                sum += wx * wy * float3(source.read(uint2(x, y)).rgb);
                weights += wx * wy;
            }
        }
        out.write(half4(half3(sum / max(weights, 1e-6f)), 1.0h), gid);
    }

    // A: the guide of the guide frame's light over each seed pixel, and the seed.
    kernel void mask_refine_down(texture2d<half, access::read> frame [[texture(0)]],
                                 texture2d<float, access::read> seed [[texture(1)]],
                                 texture2d<float, access::write> A [[texture(2)]],
                                 constant MaskRefineBand &p [[buffer(0)]],
                                 uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= p.w || gid.y >= p.rows) { return; }
        uint gy = p.s + gid.y;
        uint fw = frame.get_width(), fh = frame.get_height();
        float fx0 = float(gid.x) * float(fw) / float(p.w), fx1 = float(gid.x + 1u) * float(fw) / float(p.w);
        float fy0 = float(gy) * float(fh) / float(p.h), fy1 = float(gy + 1u) * float(fh) / float(p.h);
        int ix0 = int(floor(fx0)), ix1 = min(int(ceil(fx1)), int(fw));
        int iy0 = int(floor(fy0)), iy1 = min(int(ceil(fy1)), int(fh));
        float3 sum = float3(0.0f);
        float weights = 0.0f;
        for (int y = iy0; y < iy1; y++) {
            float wy = min(float(y + 1), fy1) - max(float(y), fy0);
            for (int x = ix0; x < ix1; x++) {
                float wx = min(float(x + 1), fx1) - max(float(x), fx0);
                sum += wx * wy * float3(frame.read(uint2(uint(x), uint(y))).rgb);
                weights += wx * wy;
            }
        }
        float3 g = mask_refined_guide(sum / max(weights, 1e-6f));
        A.write(float4(g, seed.read(uint2(gid.x, gy)).r), gid);
    }

    // Fused terms + horizontal box for A, B, C, D in a single pass using threadgroup memory (256x1 TG).
    // Sums in exact -r..+r order and divides by float(2*r+1) so output is bit-for-bit identical to separate passes.
    kernel void mask_refine_terms_box_h(texture2d<float, access::read> A [[texture(0)]],
                                        texture2d<float, access::write> outA [[texture(1)]],
                                        texture2d<float, access::write> outB [[texture(2)]],
                                        texture2d<float, access::write> outC [[texture(3)]],
                                        texture2d<float, access::write> outD [[texture(4)]],
                                        constant MaskRefineBand &p [[buffer(0)]],
                                        uint2 gid [[thread_position_in_grid]],
                                        uint tid [[thread_index_in_threadgroup]],
                                        uint2 tgPos [[threadgroup_position_in_grid]]) {
        int w = int(p.w), r = p.r;
        float denom = float(2 * r + 1);
        if (r <= 16) {
            threadgroup float4 tileA[288]; // 256 + 2 * 16
            int start = int(tgPos.x * 256u) - r;
            int count = 256 + 2 * r;
            uint row = min(gid.y, p.rows - 1u);
            for (int i = int(tid); i < count; i += 256) {
                int x = clamp(start + i, 0, w - 1);
                tileA[i] = A.read(uint2(uint(x), row));
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (gid.x >= p.w || gid.y >= p.rows) { return; }
            int center = int(tid) + r;
            float4 sA = float4(0.0f), sB = float4(0.0f), sC = float4(0.0f);
            float sD = 0.0f;
            {
                #pragma clang fp contract(off)
                for (int i = -r; i <= r; i++) {
                    float4 a = tileA[center + i];
                    float4 bTerm = float4(a.x * a.x, a.x * a.y, a.x * a.z, a.y * a.y);
                    float4 cTerm = float4(a.y * a.z, a.z * a.z, a.x * a.w, a.y * a.w);
                    float dTerm = a.z * a.w;
                    sA += a;
                    sB += bTerm;
                    sC += cTerm;
                    sD += dTerm;
                }
            }
            outA.write(sA / denom, gid);
            outB.write(sB / denom, gid);
            outC.write(sC / denom, gid);
            outD.write(float4(sD / denom, 0.0f, 0.0f, 0.0f), gid);
        } else {
            if (gid.x >= p.w || gid.y >= p.rows) { return; }
            float4 sA = float4(0.0f), sB = float4(0.0f), sC = float4(0.0f);
            float sD = 0.0f;
            {
                #pragma clang fp contract(off)
                for (int i = -r; i <= r; i++) {
                    float4 a = A.read(uint2(uint(clamp(int(gid.x) + i, 0, w - 1)), gid.y));
                    float4 bTerm = float4(a.x * a.x, a.x * a.y, a.x * a.z, a.y * a.y);
                    float4 cTerm = float4(a.y * a.z, a.z * a.z, a.x * a.w, a.y * a.w);
                    float dTerm = a.z * a.w;
                    sA += a;
                    sB += bTerm;
                    sC += cTerm;
                    sD += dTerm;
                }
            }
            outA.write(sA / denom, gid);
            outB.write(sB / denom, gid);
            outC.write(sC / denom, gid);
            outD.write(float4(sD / denom, 0.0f, 0.0f, 0.0f), gid);
        }
    }

    // Threadgroup-tiled horizontal box (256x1 TG), exact -r..+r summation order.
    kernel void mask_refine_box_h(texture2d<float, access::read> in [[texture(0)]],
                                  texture2d<float, access::write> out [[texture(1)]],
                                  constant MaskRefineBand &p [[buffer(0)]],
                                  uint2 gid [[thread_position_in_grid]],
                                  uint tid [[thread_index_in_threadgroup]],
                                  uint2 tgPos [[threadgroup_position_in_grid]]) {
        int w = int(p.w), r = p.r;
        float denom = float(2 * r + 1);
        if (r <= 16) {
            threadgroup float4 tile[288];
            int start = int(tgPos.x * 256u) - r;
            int count = 256 + 2 * r;
            uint row = min(gid.y, p.rows - 1u);
            for (int i = int(tid); i < count; i += 256) {
                int x = clamp(start + i, 0, w - 1);
                tile[i] = in.read(uint2(uint(x), row));
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (gid.x >= p.w || gid.y >= p.rows) { return; }
            int center = int(tid) + r;
            float4 s = float4(0.0f);
            for (int i = -r; i <= r; i++) { s += tile[center + i]; }
            out.write(s / denom, gid);
        } else {
            if (gid.x >= p.w || gid.y >= p.rows) { return; }
            float4 s = float4(0.0f);
            for (int i = -r; i <= r; i++) { s += in.read(uint2(uint(clamp(int(gid.x) + i, 0, w - 1)), gid.y)); }
            out.write(s / denom, gid);
        }
    }

    // The vertical box at seed row gy, over the whole seed's rows clamped to it, read from the band.
    static inline float4 mask_refine_vbox(texture2d<float, access::read> in, uint x, uint gy, constant MaskRefineBand &p) {
        float4 s = float4(0.0f);
        for (int i = -p.r; i <= p.r; i++) {
            int row = clamp(int(gy) + i, 0, int(p.h) - 1) - int(p.s);
            s += in.read(uint2(x, uint(clamp(row, 0, int(p.rows) - 1))));
        }
        return s / float(2 * p.r + 1);
    }

    // The symmetric 3 × 3 solve, LDL without pivots: the diagonal carries epsilon squared, so it is positive.
    static inline float3 mask_refine_solve3(float s00, float s01, float s02, float s11, float s12, float s22, float3 b) {
        float d1 = s00;
        float l21 = s01 / d1, l31 = s02 / d1;
        float d2 = s11 - l21 * s01;
        float l32 = (s12 - l31 * s01) / d2;
        float d3 = s22 - l31 * s02 - l32 * l32 * d2;
        float y1 = b.x, y2 = b.y - l21 * y1, y3 = b.z - l31 * y1 - l32 * y2;
        float x3 = y3 / d3;
        float x2 = y2 / d2 - l32 * x3;
        float x1 = y1 / d1 - l21 * x2 - l31 * x3;
        return float3(x1, x2, x3);
    }

    // Fused vertical box for A, B, C, D + 3x3 solve in one pass (8x32 threadgroups with on-chip vertical tiling).
    // Bit-for-bit identical to running 4 mask_refine_box_v passes followed by mask_refine_solve.
    kernel void mask_refine_box_v_solve(texture2d<float, access::read> A [[texture(0)]],
                                        texture2d<float, access::read> B [[texture(1)]],
                                        texture2d<float, access::read> C [[texture(2)]],
                                        texture2d<float, access::read> D [[texture(3)]],
                                        texture2d<float, access::write> E [[texture(4)]],
                                        constant MaskRefineBand &p [[buffer(0)]],
                                        uint2 gid [[thread_position_in_grid]],
                                        uint2 lid [[thread_position_in_threadgroup]],
                                        uint2 tgPos [[threadgroup_position_in_grid]]) {
        int r = p.r;
        float denom = float(2 * r + 1);
        float4 a, b, c;
        float d;
        if (r <= 12) {
            // 8 columns x (32 + 2*12 = 56) rows = 448 entries x 52 bytes = 23.3 KB threadgroup memory.
            threadgroup float4 tA[56][8];
            threadgroup float4 tB[56][8];
            threadgroup float4 tC[56][8];
            threadgroup float  tD[56][8];
            uint x = min(tgPos.x * 8u + lid.x, p.w - 1u);
            int gyBase = int(p.s) + int(tgPos.y * 32u) - r;
            int totalRows = 32 + 2 * r;
            for (int ry = int(lid.y); ry < totalRows; ry += 32) {
                int row = clamp(gyBase + ry, 0, int(p.h) - 1) - int(p.s);
                uint bandRow = uint(clamp(row, 0, int(p.rows) - 1));
                tA[ry][lid.x] = A.read(uint2(x, bandRow));
                tB[ry][lid.x] = B.read(uint2(x, bandRow));
                tC[ry][lid.x] = C.read(uint2(x, bandRow));
                tD[ry][lid.x] = D.read(uint2(x, bandRow)).x;
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (gid.x < p.w && gid.y < p.rows) {
                int center = int(lid.y) + r;
                float4 sA = float4(0.0f), sB = float4(0.0f), sC = float4(0.0f);
                float sD = 0.0f;
                for (int i = -r; i <= r; i++) {
                    int idx = center + i;
                    sA += tA[idx][lid.x];
                    sB += tB[idx][lid.x];
                    sC += tC[idx][lid.x];
                    sD += tD[idx][lid.x];
                }
                a = sA / denom;
                b = sB / denom;
                c = sC / denom;
                d = sD / denom;
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (gid.x >= p.w || gid.y >= p.rows) { return; }
            tA[lid.y][lid.x] = a;
            tB[lid.y][lid.x] = b;
            tC[lid.y][lid.x] = c;
            tD[lid.y][lid.x] = d;
            a = tA[lid.y][lid.x];
            b = tB[lid.y][lid.x];
            c = tC[lid.y][lid.x];
            d = tD[lid.y][lid.x];
        } else {
            if (gid.x >= p.w || gid.y >= p.rows) { return; }
            uint gy = p.s + gid.y;
            a = mask_refine_vbox(A, gid.x, gy, p);
            b = mask_refine_vbox(B, gid.x, gy, p);
            c = mask_refine_vbox(C, gid.x, gy, p);
            d = mask_refine_vbox(D, gid.x, gy, p).x;
        }
        float3 mu = a.xyz;
        float mp = a.w;
        float e2 = p.epsilon * p.epsilon;
        float s00 = b.x - mu.x * mu.x + e2, s01 = b.y - mu.x * mu.y, s02 = b.z - mu.x * mu.z;
        float s11 = b.w - mu.y * mu.y + e2, s12 = c.x - mu.y * mu.z, s22 = c.y - mu.z * mu.z + e2;
        float3 covariance = float3(c.z - mu.x * mp, c.w - mu.y * mp, d - mu.z * mp);
        float3 k = mask_refine_solve3(s00, s01, s02, s11, s12, s22, covariance);
        E.write(float4(k, mp - dot(k, mu)), gid);
    }

    // Mirrors MaskRefiner.FeatherPass in Swift.
    struct MaskFeatherPass {
        uint radius;        // weights past the centre
        uint vertical;      // 0 along rows, 1 along columns
    };

    // Feather's Gaussian, a pass along rows or down columns with the edges held: weights[0] times the texel, then weights[i] times
    // the sum of the texels i before and i after, i from 1 out, the CPU's order (`MaskFeather.blurred`). The tiled passes below add
    // the same products in the same order. This one reads its texels directly, for a kernel wider than their tiles.
    kernel void mask_feather_pass(texture2d<float, access::read> source [[texture(0)]],
                                  texture2d<float, access::write> target [[texture(1)]],
                                  constant MaskFeatherPass &p [[buffer(0)]],
                                  constant float *weights [[buffer(1)]],
                                  uint2 gid [[thread_position_in_grid]]) {
        uint w = target.get_width(), h = target.get_height();
        if (gid.x >= w || gid.y >= h) { return; }
        int2 at = int2(gid), step = p.vertical != 0u ? int2(0, 1) : int2(1, 0), last = int2(int(w) - 1, int(h) - 1);
        float sum = weights[0] * source.read(gid).r;
        for (uint i = 1u; i <= p.radius; i++) {
            int2 d = step * int(i);
            sum += weights[i] * (source.read(uint2(clamp(at - d, int2(0), last))).r + source.read(uint2(clamp(at + d, int2(0), last))).r);
        }
        target.write(float4(sum), gid);
    }

    // The tiled passes: a threadgroup stages the texels its outputs reach in threadgroup memory, every read in flight at once, and
    // each thread makes four neighbouring outputs from a window of four texels on each side that slides one texel a step, so a step
    // takes two texels for four sums. Radius at most 64 (`MaskRefiner.featherTileRadius`).
    //
    // Along rows: 32 threads, 128 outputs of a row; the sums go back through the tile so a SIMD group writes neighbouring texels.
    kernel void mask_feather_h(texture2d<float, access::read> source [[texture(0)]],
                               texture2d<float, access::write> target [[texture(1)]],
                               constant MaskFeatherPass &p [[buffer(0)]],
                               constant float *weights [[buffer(1)]],
                               uint2 tgPos [[threadgroup_position_in_grid]],
                               uint tid [[thread_index_in_threadgroup]]) {
        threadgroup float4 tile4[(128 + 128) / 4];
        threadgroup float *tile = (threadgroup float *)tile4;
        uint w = target.get_width();
        int r = int(p.radius);
        int start = int(tgPos.x * 128u) - r, count = 128 + 2 * r;
        uint row = tgPos.y;
        float v[8];
        for (int k = 0; k < 8; k++) {
            int i = int(tid) + k * 32;
            v[k] = source.read(uint2(uint(clamp(start + min(i, count - 1), 0, int(w) - 1)), row)).r;
        }
        for (int k = 0; k < 8; k++) {
            int i = int(tid) + k * 32;
            if (i < count) { tile[i] = v[k]; }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        int c = int(tid) * 4 + r;
        float4 sum = weights[0] * float4(tile[c], tile[c + 1], tile[c + 2], tile[c + 3]);
        if (r > 0) {
            float4 L = float4(tile[c - 1], tile[c], tile[c + 1], tile[c + 2]);
            float4 R = float4(tile[c + 1], tile[c + 2], tile[c + 3], tile[c + 4]);
            for (int i = 1; i <= r; i++) {
                sum += weights[i] * (L + R);
                if (i < r) {
                    L = float4(tile[c - i - 1], L.xyz);
                    R = float4(R.yzw, tile[c + 4 + i]);
                }
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        tile4[tid] = sum;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (int k = 0; k < 4; k++) {
            uint i = tid + uint(k * 32), x = tgPos.x * 128u + i;
            if (x < w) { target.write(float4(tile[i]), uint2(x, row)); }
        }
    }

    // Down columns: 16 by 16 threads, 16 columns by 64 rows of outputs.
    kernel void mask_feather_v(texture2d<float, access::read> source [[texture(0)]],
                               texture2d<float, access::write> target [[texture(1)]],
                               constant MaskFeatherPass &p [[buffer(0)]],
                               constant float *weights [[buffer(1)]],
                               uint2 lid [[thread_position_in_threadgroup]],
                               uint2 tgPos [[threadgroup_position_in_grid]]) {
        threadgroup float tile[64 + 128][16];
        uint w = target.get_width(), h = target.get_height();
        int r = int(p.radius);
        uint x = min(tgPos.x * 16u + lid.x, w - 1u);
        int yBase = int(tgPos.y * 64u) - r, totalRows = 64 + 2 * r;
        for (int ry = int(lid.y); ry < totalRows; ry += 16) {
            tile[ry][lid.x] = source.read(uint2(x, uint(clamp(yBase + ry, 0, int(h) - 1)))).r;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        int c = int(lid.y) * 4 + r;
        uint lx = lid.x;
        float4 sum = weights[0] * float4(tile[c][lx], tile[c + 1][lx], tile[c + 2][lx], tile[c + 3][lx]);
        if (r > 0) {
            float4 L = float4(tile[c - 1][lx], tile[c][lx], tile[c + 1][lx], tile[c + 2][lx]);
            float4 R = float4(tile[c + 1][lx], tile[c + 2][lx], tile[c + 3][lx], tile[c + 4][lx]);
            for (int i = 1; i <= r; i++) {
                sum += weights[i] * (L + R);
                if (i < r) {
                    L = float4(tile[c - i - 1][lx], L.xyz);
                    R = float4(R.yzw, tile[c + 4 + i][lx]);
                }
            }
        }
        uint gx = tgPos.x * 16u + lid.x, y0 = tgPos.y * 64u + lid.y * 4u;
        if (gx >= w) { return; }
        for (uint k = 0; k < 4; k++) { if (y0 + k < h) { target.write(float4(sum[k]), uint2(gx, y0 + k)); } }
    }

    // A contrast about 0.5 on the finished coefficients, in place, as V5 measured it: (g a, g b + (1 - g) / 2). `crisp`, V7's frozen edge.
    kernel void mask_refine_contrast(texture2d<float, access::read_write> co [[texture(0)]],
                                     constant float &gain [[buffer(0)]],
                                     uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= co.get_width() || gid.y >= co.get_height()) { return; }
        float4 c = co.read(gid);
        float g = gain;
        co.write(float4(c.xyz * g, c.w * g + (1.0f - g) * 0.5f), gid);
    }

    // A `matte`'s stored alpha at each texel of the slice, sampled as tier 2 samples it at a pixel. `alpha` is the view that reads (0, 0, 0, a);
    // no guide, no decode.
    kernel void mask_refine_alpha_field(texture2d<float, access::sample> alpha [[texture(0)]],
                                        texture2d<float, access::write> out [[texture(1)]],
                                        uint2 gid [[thread_position_in_grid]]) {
        uint w = out.get_width(), h = out.get_height();
        if (gid.x >= w || gid.y >= h) { return; }
        constexpr sampler cs(filter::linear, address::clamp_to_edge, coord::normalized);
        float2 uv = (float2(gid) + 0.5f) / float2(w, h);
        out.write(float4(alpha.sample(cs, uv).a), gid);
    }

    // The last vertical box, written into rows of the whole coefficient texture, threadgroup-tiled (8x32 for grid=1, 8x16 for grid=2).
    // On a grid of 2 a texel is the mean of its 2 × 2 seed pixels' results, the seed's last row and column repeated where its side is odd.
    kernel void mask_refine_out(texture2d<float, access::read> in [[texture(0)]],
                                texture2d<float, access::write> out [[texture(1)]],
                                constant MaskRefineBand &p [[buffer(0)]],
                                uint2 gid [[thread_position_in_grid]],
                                uint2 lid [[thread_position_in_threadgroup]],
                                uint2 tgPos [[threadgroup_position_in_grid]]) {
        int r = p.r;
        float denom = float(2 * r + 1);
        if (p.grid == 1u && r <= 12) {
            threadgroup float4 tile[56][8]; // (32 + 2*12) x 8 = 7.2 KB
            uint x = min(tgPos.x * 8u + lid.x, p.w - 1u);
            int gyBase = int(p.outRow0 + tgPos.y * 32u) - r;
            int totalRows = 32 + 2 * r;
            for (int ry = int(lid.y); ry < totalRows; ry += 32) {
                int row = clamp(gyBase + ry, 0, int(p.h) - 1) - int(p.s);
                tile[ry][lid.x] = in.read(uint2(x, uint(clamp(row, 0, int(p.rows) - 1))));
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (gid.x >= p.outWidth || gid.y >= p.outRows) { return; }
            int center = int(lid.y) + r;
            float4 s = float4(0.0f);
            for (int i = -r; i <= r; i++) { s += tile[center + i][lid.x]; }
            out.write(s / denom, uint2(gid.x, p.outRow0 + gid.y));
            return;
        }
        if (p.grid == 2u && r <= 12) {
            // 8x16 output tile -> 16x32 seed pixels (+2r vertical halo = 56 rows x 16 cols = 14.3 KB).
            threadgroup float4 tile[56][16];
            uint x0Tile = tgPos.x * 16u;
            int gyBase = int(2u * (p.outRow0 + tgPos.y * 16u)) - r;
            int totalRows = 32 + 2 * r;
            uint tid = lid.y * 8u + lid.x; // 0..127
            uint totalElems = uint(totalRows) * 16u;
            for (uint idx = tid; idx < totalElems; idx += 128u) {
                uint lx = idx & 15u;
                int ry = int(idx >> 4);
                uint sx = min(x0Tile + lx, p.w - 1u);
                int row = clamp(gyBase + ry, 0, int(p.h) - 1) - int(p.s);
                tile[ry][lx] = in.read(uint2(sx, uint(clamp(row, 0, int(p.rows) - 1))));
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (gid.x >= p.outWidth || gid.y >= p.outRows) { return; }
            uint rowOut = p.outRow0 + gid.y;
            uint lx0 = 2u * lid.x;
            uint lx1 = (2u * gid.x + 1u < p.w) ? (lx0 + 1u) : lx0;
            int c0 = int(2u * lid.y) + r;
            int c1 = (2u * rowOut + 1u < p.h) ? (c0 + 1) : c0;
            float4 s00 = float4(0.0f), s10 = float4(0.0f), s01 = float4(0.0f), s11 = float4(0.0f);
            for (int i = -r; i <= r; i++) {
                s00 += tile[c0 + i][lx0];
                s10 += tile[c0 + i][lx1];
                s01 += tile[c1 + i][lx0];
                s11 += tile[c1 + i][lx1];
            }
            float4 sum = (s00 / denom) + (s10 / denom) + (s01 / denom) + (s11 / denom);
            out.write(sum * 0.25f, uint2(gid.x, rowOut));
            return;
        }
        if (gid.x >= p.outWidth || gid.y >= p.outRows) { return; }
        uint row = p.outRow0 + gid.y;
        if (p.grid == 1u) {
            out.write(mask_refine_vbox(in, gid.x, row, p), uint2(gid.x, row));
            return;
        }
        uint x0 = 2u * gid.x, x1 = min(x0 + 1u, p.w - 1u);
        uint y0 = 2u * row, y1 = min(y0 + 1u, p.h - 1u);
        float4 sum = mask_refine_vbox(in, x0, y0, p) + mask_refine_vbox(in, x1, y0, p)
                   + mask_refine_vbox(in, x0, y1, p) + mask_refine_vbox(in, x1, y1, p);
        out.write(sum * 0.25f, uint2(gid.x, row));
    }
    """
}

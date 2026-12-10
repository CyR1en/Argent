extension ShaderSource {
    /// Presence's analysis kernels (`PresenceAnalysisBuilder`), compiled after `toneBase` in a library of their own, since they call its
    /// helpers and share its structs.
    static let presenceAnalysis = """
    #include <metal_stdlib>
    using namespace metal;

    // Where a band of a field sits: a texture holding field rows from `inOrigin`, another from `outOrigin`, and the rows a pass writes,
    // from `first`, a segment's start, up to `stop`.
    struct PresenceBand {
        uint fieldWidth;
        uint fieldHeight;
        uint inOrigin;
        uint outOrigin;
        uint first;
        uint stop;
    };

    // SIMD 8-lane-per-output-pixel luminance area average for Clarity's guide (100% bit-exact with tone_base_guide).
    // Dispatched with width = ow * 8, height = oh, threadgroup = 32 x 8 (4 output pixels per SIMD group).
    kernel void presence_clarity_guide(texture2d<half, access::read> frame [[texture(0)]],
                                       texture2d<float, access::write> out [[texture(1)]],
                                       uint2 gid [[thread_position_in_grid]],
                                       uint simdLane [[thread_index_in_simdgroup]]) {
        uint ow = out.get_width(), oh = out.get_height();
        uint ox = gid.x >> 3u, oy = gid.y;
        uint lane = gid.x & 7u;
        if (ox >= ow || oy >= oh) { return; }
        uint sw = frame.get_width(), sh = frame.get_height();
        uint x0 = ox * sw, x1 = x0 + sw, y0 = oy * sh, y1 = y0 + sh;
        uint ix0 = x0 / ow, ix1 = min((x1 + ow - 1u) / ow, sw);
        uint iy0 = y0 / oh, iy1 = min((y1 + oh - 1u) / oh, sh);
        uint yCount = iy1 - iy0, xCount = ix1 - ix0;
        const float3 lumaW(0.2627f, 0.6780f, 0.0593f);
        float wFullX = float(ow);
        float wxFirst = float(min((ix0 + 1u) * ow, x1) - x0);
        float wxLast = float(x1 - (ix1 - 1u) * ow);
        if (yCount <= 8u && xCount <= 8u) {
            float wy = 0.0f;
            float row = 0.0f;
            if (lane < yCount) {
                uint y = iy0 + lane;
                wy = float(min((y + 1u) * oh, y1) - max(y * oh, y0));
                // The row's texels read whole before they are summed, eight in flight; the sums are the loop's, in its order.
                float3 v[8];
                for (uint k = 0u; k < 8u; k++) { v[k] = float3(frame.read(uint2(min(ix0 + k, ix1 - 1u), y)).rgb); }
                row = wxFirst * dot(v[0], lumaW);
                if (xCount > 1u) {
                    float3 last = v[1];
                    for (uint k = 1u; k < 8u; k++) {
                        if (k + 1u < xCount) { row += wFullX * dot(v[k], lumaW); }
                        if (k + 1u == xCount) { last = v[k]; }
                    }
                    row += wxLast * dot(last, lumaW);
                }
            }
            uint baseLane = simdLane & ~7u;
            float sum = 0.0f;
            for (uint k = 0u; k < yCount; k++) {
                sum += simd_shuffle(wy, baseLane + k) * simd_shuffle(row, baseLane + k);
            }
            if (lane == 0u) {
                float luminance = sum / (float(sw) * float(sh));
                out.write(float4(clamp(log2(sqrt(luminance * luminance + 1e-12f)), -40.0f, 40.0f), 0.0f, 0.0f, 0.0f), uint2(ox, oy));
            }
        } else {
            // A footprint over eight texels across or down: its rows eight at a time, a lane each, each row summed as one thread sums
            // it, and the rows' weighted sums added in order as the loop adds them, so the eight lanes share the work to the same bits.
            uint baseLane = simdLane & ~7u;
            float sum = 0.0f;
            for (uint y8 = iy0; y8 < iy1; y8 += 8u) {
                uint y = y8 + lane;
                float wy = 0.0f;
                float row = 0.0f;
                if (y < iy1) {
                    wy = float(min((y + 1u) * oh, y1) - max(y * oh, y0));
                    row = wxFirst * dot(float3(frame.read(uint2(ix0, y)).rgb), lumaW);
                    if (ix0 + 1u < ix1) {
                        for (uint x = ix0 + 1u; x + 1u < ix1; x++) {
                            row += wFullX * dot(float3(frame.read(uint2(x, y)).rgb), lumaW);
                        }
                        row += wxLast * dot(float3(frame.read(uint2(ix1 - 1u, y)).rgb), lumaW);
                    }
                }
                uint rows = min(8u, iy1 - y8);
                for (uint k = 0u; k < rows; k++) {
                    sum += simd_shuffle(wy, baseLane + k) * simd_shuffle(row, baseLane + k);
                }
            }
            if (lane == 0u) {
                float luminance = sum / (float(sw) * float(sh));
                out.write(float4(clamp(log2(sqrt(luminance * luminance + 1e-12f)), -40.0f, 40.0f), 0.0f, 0.0f, 0.0f), uint2(ox, oy));
            }
        }
    }

    // tone_base_guide for a band of the field's rows, field row `outOrigin + gid.y` into the band's row gid.y. The same sums in the
    // same order, so a band's guide is the whole field's to the bit.
    kernel void presence_band_guide(texture2d<half, access::read> frame [[texture(0)]],
                                    texture2d<float, access::write> out [[texture(1)]],
                                    constant PresenceBand &band [[buffer(0)]],
                                    uint2 gid [[thread_position_in_grid]]) {
        uint ow = band.fieldWidth, oh = band.fieldHeight, fieldRow = band.outOrigin + gid.y;
        if (gid.x >= ow || gid.y >= out.get_height() || fieldRow >= oh) { return; }
        uint sw = frame.get_width(), sh = frame.get_height();
        uint x0 = gid.x * sw, x1 = x0 + sw, y0 = fieldRow * sh, y1 = y0 + sh;
        uint ix0 = x0 / ow, ix1 = min((x1 + ow - 1u) / ow, sw);
        uint iy0 = y0 / oh, iy1 = min((y1 + oh - 1u) / oh, sh);
        const float3 lumaW(0.2627f, 0.6780f, 0.0593f);
        float wFullX = float(ow);
        float wxFirst = float(min((ix0 + 1u) * ow, x1) - x0);
        float wxLast = float(x1 - (ix1 - 1u) * ow);
        float sum = 0.0f;
        for (uint y = iy0; y < iy1; y++) {
            float wy = float(min((y + 1u) * oh, y1) - max(y * oh, y0));
            float row = wxFirst * dot(float3(frame.read(uint2(ix0, y)).rgb), lumaW);
            if (ix0 + 1u < ix1) {
                for (uint x = ix0 + 1u; x + 1u < ix1; x++) {
                    row += wFullX * dot(float3(frame.read(uint2(x, y)).rgb), lumaW);
                }
                row += wxLast * dot(float3(frame.read(uint2(ix1 - 1u, y)).rgb), lumaW);
            }
            sum += wy * row;
        }
        float luminance = sum / (float(sw) * float(sh));
        out.write(float4(clamp(log2(sqrt(luminance * luminance + 1e-12f)), -40.0f, 40.0f), 0.0f, 0.0f, 0.0f), gid);
    }

    // A band's texel `i` along line `line`, its index clamped to `lo` to `hi`: along the rows the line is a row of the band's texture
    // and `i` a column, down the columns the line is a column and `i` a field row the texture holds from `origin`. `presence_band_box`
    // gives the field's edges, where tone_base_at clamps, narrowed down the columns to the rows the texture holds.
    static inline float2 presence_band_texel(texture2d<float, access::read> in, int line, int i, int lo, int hi, uint origin, bool columns) {
        uint j = uint(clamp(i, lo, hi));
        return in.read(columns ? uint2(uint(line), j - origin) : uint2(j, uint(line))).rg;
    }

    static inline float3 presence_band_window(texture2d<float, access::read> in, int line, int i, int r, int lo, int hi, uint origin,
                                              bool columns, float2 c, uint stage) {
        float3 sum = float3(0.0f);
        for (int j = i - r; j <= i + r; j++) { sum += tone_base_terms(presence_band_texel(in, line, j, lo, hi, origin, columns), c, stage); }
        return sum;
    }

    // tone_base_box's pass along the rows or down the columns of a band, for the field rows `first` to `stop`: the same running sums in
    // the same order, slid from a segment's start as the whole field's pass slides them, so every texel it writes is that pass's to the
    // bit. A thread reads the texels of its next eight steps before taking them, so it waits on a read once per eight. Along the rows a
    // thread's line is a row from `first` and its segments run across the field; down the columns its line is a column and its segments
    // run from `first`. `in` must hold every row a window reads: `radius` rows past each end, or to the field's edge.
    template <bool COLUMNS>
    static inline void presence_band_box(texture2d<float, access::read> in, texture2d<float, access::write> out,
                                         constant ToneBaseParams &p, constant ToneBasePass &pass, constant PresenceBand &band, uint2 gid) {
        const int length = int(COLUMNS ? band.fieldHeight : band.fieldWidth);
        const int r = int(pass.stage == 0 ? p.radius : p.coefficientRadius);
        int line, start, end;
        uint origin, writeOrigin;
        if (COLUMNS) {
            line = int(gid.x);
            start = int(band.first + gid.y * p.segment);
            if (line >= int(band.fieldWidth) || start >= int(band.stop)) { return; }
            end = min(start + int(p.segment), int(band.stop));
            origin = band.inOrigin;
            writeOrigin = band.outOrigin;
        } else {
            const int row = int(band.first) + int(gid.x);
            start = int(gid.y * p.segment);
            if (row >= int(band.stop) || start >= length) { return; }
            end = min(start + int(p.segment), length);
            line = row - int(band.inOrigin);
            origin = 0;
            writeOrigin = uint(row) - band.outOrigin;
        }
        // The texels a read may take: the field's, where tone_base_at clamps, and down the columns only the rows the band's texture
        // holds. Every texel a written value sums is in both, so it reads as before; the read-ahead that is never summed, a row before
        // a segment's first step and up to seven past its last, would reach past an inner band's rows and stays in its texture.
        const int lo = COLUMNS ? int(origin) : 0;
        const int hi = COLUMNS ? min(length - 1, int(origin) + int(in.get_height()) - 1) : length - 1;
        const float scale = 1.0f / float(2 * r + 1);
        float2 c = presence_band_texel(in, line, start, lo, hi, origin, COLUMNS);
        float3 sum = presence_band_window(in, line, start, r, lo, hi, origin, COLUMNS, c, pass.stage);
        for (int i = start; i < end; i += 8) {
            float2 entering[8], leaving[8];
            for (int k = 0; k < 8; k++) {
                entering[k] = presence_band_texel(in, line, i + k + r, lo, hi, origin, COLUMNS);
                leaving[k] = presence_band_texel(in, line, i + k - r - 1, lo, hi, origin, COLUMNS);
            }
            for (int k = 0; k < 8; k++) {
                const int at = i + k;
                if (at >= end) { break; }
                if (at > start) {
                    sum += tone_base_terms(entering[k], c, pass.stage) - tone_base_terms(leaving[k], c, pass.stage);
                }
                float3 m = sum * scale;
                float2 moved = pass.stage == 0 ? float2(m.x, 0.0f) : m.xy;
                if (any(abs(moved) > 4.0f)) {
                    c += moved;
                    sum = presence_band_window(in, line, at, r, lo, hi, origin, COLUMNS, c, pass.stage);
                    m = sum * scale;
                }
                float2 value;
                if (pass.stage != 0) {
                    value = c + m.xy;
                } else {
                    float mean = c.x + m.x;
                    float variance = max(m.y - m.x * m.x + m.z, 0.0f);
                    if (COLUMNS) {
                        float a = variance / (variance + p.epsilon);
                        value = float2(a, mean - a * mean);
                    } else {
                        value = float2(mean, variance);
                    }
                }
                out.write(float4(value, 0.0f, 0.0f), COLUMNS ? uint2(uint(line), uint(at) - writeOrigin) : uint2(uint(at), writeOrigin));
            }
        }
    }

    kernel void presence_band_rows(texture2d<float, access::read> in [[texture(0)]],
                                   texture2d<float, access::write> out [[texture(1)]],
                                   constant ToneBaseParams &p [[buffer(0)]],
                                   constant ToneBasePass &pass [[buffer(1)]],
                                   constant PresenceBand &band [[buffer(2)]],
                                   uint2 gid [[thread_position_in_grid]]) {
        presence_band_box<false>(in, out, p, pass, band, gid);
    }

    kernel void presence_band_columns(texture2d<float, access::read> in [[texture(0)]],
                                      texture2d<float, access::write> out [[texture(1)]],
                                      constant ToneBaseParams &p [[buffer(0)]],
                                      constant ToneBasePass &pass [[buffer(1)]],
                                      constant PresenceBand &band [[buffer(2)]],
                                      uint2 gid [[thread_position_in_grid]]) {
        presence_band_box<true>(in, out, p, pass, band, gid);
    }

    // Dehaze's field (fit_dehaze.py's Field), on buffers the CPU reads for the airlight with no copy.
    struct PresenceHaze {
        float4 airlight;
        float4 luma;
        uint width;
        uint height;
        int radius;
        float omega;
        float guideFloor;
    };

    // SIMD 8-lane-per-output-pixel RGB area average for Dehaze (100% bit-exact with presence_haze_area).
    kernel void presence_haze_area(texture2d<half, access::read> frame [[texture(0)]],
                                   device float4 *field [[buffer(0)]],
                                   constant PresenceHaze &p [[buffer(1)]],
                                   uint2 gid [[thread_position_in_grid]],
                                   uint simdLane [[thread_index_in_simdgroup]]) {
        uint ow = p.width, oh = p.height;
        uint ox = gid.x >> 3u, oy = gid.y;
        uint lane = gid.x & 7u;
        if (ox >= ow || oy >= oh) { return; }
        uint sw = frame.get_width(), sh = frame.get_height();
        uint x0 = ox * sw, x1 = x0 + sw, y0 = oy * sh, y1 = y0 + sh;
        uint ix0 = x0 / ow, ix1 = min((x1 + ow - 1u) / ow, sw);
        uint iy0 = y0 / oh, iy1 = min((y1 + oh - 1u) / oh, sh);
        uint yCount = iy1 - iy0, xCount = ix1 - ix0;
        float wFullX = float(ow);
        float wxFirst = float(min((ix0 + 1u) * ow, x1) - x0);
        float wxLast = float(x1 - (ix1 - 1u) * ow);
        if (yCount <= 8u && xCount <= 8u) {
            float wy = 0.0f;
            float3 row = float3(0.0f);
            if (lane < yCount) {
                uint y = iy0 + lane;
                wy = float(min((y + 1u) * oh, y1) - max(y * oh, y0));
                // The row's texels read whole before they are summed, eight in flight; the sums are the loop's, in its order.
                float3 v[8];
                for (uint k = 0u; k < 8u; k++) { v[k] = float3(frame.read(uint2(min(ix0 + k, ix1 - 1u), y)).rgb); }
                row = wxFirst * v[0];
                if (xCount > 1u) {
                    float3 last = v[1];
                    for (uint k = 1u; k < 8u; k++) {
                        if (k + 1u < xCount) { row += wFullX * v[k]; }
                        if (k + 1u == xCount) { last = v[k]; }
                    }
                    row += wxLast * last;
                }
            }
            // Each row's weight and sum to the pixel's first lane, which adds them in order as one thread would.
            uint baseLane = simdLane & ~7u;
            float3 sum = float3(0.0f);
            for (uint k = 0u; k < yCount; k++) {
                sum += simd_shuffle(wy, baseLane + k)
                       * float3(simd_shuffle(row.x, baseLane + k), simd_shuffle(row.y, baseLane + k), simd_shuffle(row.z, baseLane + k));
            }
            if (lane == 0u) {
                field[oy * ow + ox] = float4(clamp(sum / (float(sw) * float(sh)), -65504.0f, 65504.0f), 0.0f);
            }
        } else {
            // A footprint over eight texels across or down, as `presence_clarity_guide` takes it: a row a lane, eight at a time, the
            // rows' weighted sums added in the loop's order.
            uint baseLane = simdLane & ~7u;
            float3 sum = float3(0.0f);
            for (uint y8 = iy0; y8 < iy1; y8 += 8u) {
                uint y = y8 + lane;
                float wy = 0.0f;
                float3 row = float3(0.0f);
                if (y < iy1) {
                    wy = float(min((y + 1u) * oh, y1) - max(y * oh, y0));
                    row = wxFirst * float3(frame.read(uint2(ix0, y)).rgb);
                    if (ix0 + 1u < ix1) {
                        for (uint x = ix0 + 1u; x + 1u < ix1; x++) {
                            row += wFullX * float3(frame.read(uint2(x, y)).rgb);
                        }
                        row += wxLast * float3(frame.read(uint2(ix1 - 1u, y)).rgb);
                    }
                }
                uint rows = min(8u, iy1 - y8);
                for (uint k = 0u; k < rows; k++) {
                    sum += simd_shuffle(wy, baseLane + k)
                           * float3(simd_shuffle(row.x, baseLane + k), simd_shuffle(row.y, baseLane + k), simd_shuffle(row.z, baseLane + k));
                }
            }
            if (lane == 0u) {
                field[oy * ow + ox] = float4(clamp(sum / (float(sw) * float(sh)), -65504.0f, 65504.0f), 0.0f);
            }
        }
    }

    // Threadgroup-tiled horizontal dark-channel erosion (256x1 TG), exact edge-clamped minimum.
    kernel void presence_haze_dark_rows(device const float4 *field [[buffer(0)]],
                                        device float *out [[buffer(1)]],
                                        constant PresenceHaze &p [[buffer(2)]],
                                        uint2 gid [[thread_position_in_grid]],
                                        uint tid [[thread_index_in_threadgroup]],
                                        uint2 tgPos [[threadgroup_position_in_grid]]) {
        int w = int(p.width), h = int(p.height), r = p.radius;
        if (r <= 64) {
            threadgroup float tile[384]; // 256 + 2 * 64
            int start = int(tgPos.x * 256u) - r;
            int count = 256 + 2 * r;
            uint rowOff = min(gid.y, uint(h - 1)) * p.width;
            for (int i = int(tid); i < count; i += 256) {
                int x = clamp(start + i, 0, w - 1);
                float3 c = field[rowOff + uint(x)].rgb / p.airlight.rgb;
                tile[i] = min3(c.r, c.g, c.b);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (gid.x >= p.width || gid.y >= p.height) { return; }
            int center = int(tid) + r;
            float least = tile[center];
            for (int dx = 1; dx <= r; dx++) {
                least = min(least, min(tile[center - dx], tile[center + dx]));
            }
            out[gid.y * p.width + gid.x] = least;
        } else {
            if (gid.x >= p.width || gid.y >= p.height) { return; }
            uint rowOff = gid.y * p.width;
            float least = FLT_MAX;
            for (int dx = -r; dx <= r; dx++) {
                float3 c = field[rowOff + uint(clamp(int(gid.x) + dx, 0, w - 1))].rgb / p.airlight.rgb;
                least = min(least, min3(c.r, c.g, c.b));
            }
            out[rowOff + gid.x] = least;
        }
    }

    // Threadgroup-tiled vertical erosion (16x32 TG), exact edge-clamped minimum.
    kernel void presence_haze_erode_columns(device const float *in [[buffer(0)]],
                                            device float *out [[buffer(1)]],
                                            constant PresenceHaze &p [[buffer(2)]],
                                            uint2 gid [[thread_position_in_grid]],
                                            uint2 lid [[thread_position_in_threadgroup]],
                                            uint2 tgPos [[threadgroup_position_in_grid]]) {
        int w = int(p.width), h = int(p.height), r = p.radius;
        if (r <= 64) {
            threadgroup float tile[160][16]; // (32 + 2*64) x 16 = 10.2 KB
            uint x = min(tgPos.x * 16u + lid.x, uint(w - 1));
            int yBase = int(tgPos.y * 32u) - r;
            int totalRows = 32 + 2 * r;
            for (int ry = int(lid.y); ry < totalRows; ry += 32) {
                int y = clamp(yBase + ry, 0, h - 1);
                tile[ry][lid.x] = in[uint(y) * p.width + x];
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (gid.x >= p.width || gid.y >= p.height) { return; }
            int center = int(lid.y) + r;
            float least = tile[center][lid.x];
            for (int dy = 1; dy <= r; dy++) {
                least = min(least, min(tile[center - dy][lid.x], tile[center + dy][lid.x]));
            }
            out[gid.y * p.width + gid.x] = least;
        } else {
            if (gid.x >= p.width || gid.y >= p.height) { return; }
            float least = in[gid.y * p.width + gid.x];
            for (int dy = -r; dy <= r; dy++) {
                least = min(least, in[uint(clamp(int(gid.y) + dy, 0, h - 1)) * p.width + gid.x]);
            }
            out[gid.y * p.width + gid.x] = least;
        }
    }

    kernel void presence_haze_terms(device const float4 *field [[buffer(0)]],
                                    device const float *dark [[buffer(1)]],
                                    texture2d<float, access::write> out [[texture(0)]],
                                    constant PresenceHaze &p [[buffer(2)]],
                                    uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= p.width || gid.y >= p.height) { return; }
        uint i = gid.y * p.width + gid.x;
        float g = log2(max(dot(field[i].rgb, p.luma.rgb), p.guideFloor));
        out.write(float4(g, 1.0f - p.omega * dark[i], 0.0f, 0.0f), gid);
    }

    struct PresenceHazeBox {
        int radius;
        float epsilon;
        uint columns;
    };

    // The guided filter of t under g, its boxes summed whole about each pixel, of offsets from the pixel's own values so the sums stay
    // small. Along the rows from (g, t): the window's means, the variance of g and the covariance of g and t. Down the columns from
    // those: the variance of the square window is the mean of the rows' variances plus the variance of their means, and the
    // covariance likewise; then a = cov / (var + epsilon) and b = mean t - a mean g.
    // Four pixels a thread, along the pass: the window's texels are read once for the four, and each pixel sums its own offsets in
    // the order one pixel alone sums them.
    kernel void presence_haze_box(texture2d<float, access::read> in [[texture(0)]],
                                  texture2d<float, access::write> out [[texture(1)]],
                                  constant PresenceHazeBox &p [[buffer(0)]],
                                  uint2 gid [[thread_position_in_grid]]) {
        const int w = int(in.get_width()), h = int(in.get_height());
        const bool columns = p.columns != 0;
        const int2 first = columns ? int2(gid.x, gid.y * 4) : int2(gid.x * 4, gid.y);
        const int length = columns ? h : w;
        const int at = columns ? first.y : first.x;
        if (first.x >= w || first.y >= h) { return; }
        float2 c[4];
        float4 moments[4];
        float2 within[4];
        for (int k = 0; k < 4; k++) {
            const int i = min(at + k, length - 1);
            c[k] = in.read(columns ? uint2(first.x, i) : uint2(i, first.y)).xy;
            moments[k] = float4(0.0f);
            within[k] = float2(0.0f);
        }
        for (int t = 0; t < 2 * p.radius + 4; t++) {
            const int j = clamp(at - p.radius + t, 0, length - 1);
            const float4 v = in.read(columns ? uint2(first.x, j) : uint2(j, first.y));
            for (int k = 0; k < 4; k++) {
                if (t >= k && t <= k + 2 * p.radius) {
                    float d = v.x - c[k].x, e = v.y - c[k].y;
                    moments[k] += float4(d, e, d * d, d * e);
                    if (columns) { within[k] += v.zw; }
                }
            }
        }
        float n = float(2 * p.radius + 1);
        for (int k = 0; k < 4; k++) {
            if (at + k >= length) { break; }
            const uint2 to = columns ? uint2(first.x, at + k) : uint2(at + k, first.y);
            float4 m = moments[k] / n;
            float2 wi = within[k] / n;
            float meanG = c[k].x + m.x, meanT = c[k].y + m.y;
            float variance = m.z - m.x * m.x + wi.x;
            float covariance = m.w - m.x * m.y + wi.y;
            if (!columns) {
                out.write(float4(meanG, meanT, variance, covariance), to);
            } else {
                float a = covariance / (max(variance, 0.0f) + p.epsilon);
                out.write(float4(a, meanT - a * meanG, 0.0f, 0.0f), to);
            }
        }
    }

    """
}

extension ShaderSource {
    static let defringe = #"""
    #include <metal_stdlib>
    using namespace metal;
    struct DefringeParams {
        uint firstRow, scratchFirstRow;
        float purpleRadius, purpleLow, purpleHigh, greenRadius, greenLow, greenHigh;
        float chromaLow, chromaHigh, y0, donorColour, frontier, feather;
        uint endRow, scratchEndRow, blockOffset, layerRows;
    };
    // Rows per flag: the repair takes a column's 8 rows at once, sharing the vertical sums' reads between them.
    #define DF_ROWS 8
    // Columns per horizontal threadgroup; the threadgroup's donors, its columns and the reach either side, are sized per dispatch.
    #define DF_SPAN 128
    // Offsets in the tables buffer: each track's 21 knots then its 72 strengths, then each track's knot index by whole degree.
    #define DF_TRACK 93
    #define DF_INDEX 186
    #define DF_DEGREES 721

    float3 yk(float3 rgb) { return float3(dot(rgb, float3(0.2627,0.6780,0.0593)), rgb.r-rgb.g, rgb.b-rgb.g); }
    float hue_angle(float2 e) {
        float angle=atan2(0.629564*e.x-0.533624*e.y, 0.343440*e.x+0.183699*e.y) * (180.0/M_PI_F);
        if (angle < 0) angle += 360;
        return angle;
    }
    // A track's score at `angle`. The knot below the angle is the last whose whole degree the angle reaches, or the one after it
    // when that knot lies within the angle's degree (knots stand degrees apart), as the search over every knot finds it; a hue
    // the strengths give nothing scores nothing, as their product with any coordinate is.
    float hue_score(float angle, float low, float high, constant float* table, constant float* index, float feather) {
        float x = angle/5;
        int j = min(int(x),71);
        float K = mix(table[21+j], table[21+(j+1)%72], x-j);
        if (K == 0) return 0;
        float a = angle;
        if (a < (table[0]+table[20])*0.5-180) a += 360;
        int i = int(index[clamp(int(a), 0, DF_DEGREES - 1)]);
        if (i < 19 && a >= table[i+1]) i += 1;
        float t = i*5 + 5*(a-table[i])/(table[i+1]-table[i]);
        return K * clamp((t-low+feather)/feather,0.0,1.0) * clamp((high+feather-t)/feather,0.0,1.0);
    }
    // The bands' weights at `p`: band 0 purple when it runs, else green; band 1 green when both run.
    template <int B>
    float2 band_weights(float3 p, constant DefringeParams& P, constant float* tables) {
        const bool purple0 = B == 2 || P.purpleRadius > 0;
        float floor = smoothstep(P.chromaLow, P.chromaHigh, length(p.yz)/(p.x+P.y0));
        float k0 = 0, k1 = 0;
        if (floor != 0) {
            const float angle = hue_angle(p.yz);
            const int track = purple0 ? 0 : 1;
            k0 = floor*hue_score(angle, purple0 ? P.purpleLow : P.greenLow, purple0 ? P.purpleHigh : P.greenHigh,
                                 tables + DF_TRACK * track, tables + DF_INDEX + DF_DEGREES * track, P.feather);
            if (B == 2) {
                k1 = floor*hue_score(angle, P.greenLow, P.greenHigh, tables + DF_TRACK, tables + DF_INDEX + DF_DEGREES, P.feather);
            }
        }
        return float2(k0, k1);
    }

    // Fewer than one pixel in twenty has a weight in a typical frame, so the passes after this one work only near those that do.
    // One thread per pixel of the scratch rows, a threadgroup per 32 columns of an 8-row block counted from the band's first row:
    // the bands' weights for the donors and the repair, the copy of the scene the repair overwrites where it changes a pixel, and
    // per column and block which bands have a weighted pixel there (as the repair takes one only where it lies on the axis), the
    // blocks with any listed for the repair's indirect dispatch.
    template <int B>
    void defringe_flags_impl(texture2d<half,access::read> scene, texture2d<half,access::write> out,
                             texture2d<uint,access::write> flags, texture2d<float,access::write> weights,
                             constant DefringeParams& P, constant float* tables, device atomic_uint* control, device uint* list,
                             uint2 gid, uint2 group, uint2 local, threadgroup uint* bitsOf) {
        const int x = int(gid.x), width = int(scene.get_width());
        const int block = int(group.y) - int(P.blockOffset);
        const int first = int(P.firstRow), end = int(P.endRow), sf = int(P.scratchFirstRow), se = int(P.scratchEndRow);
        const int y = first + block * DF_ROWS + int(local.y);
        uint bits = 0;
        if (x < width && y >= sf && y < se) {
            const half4 original = scene.read(uint2(x, y));
            const float3 p = yk(float3(original.rgb));
            const float2 w = band_weights<B>(p, P, tables);
            weights.write(float4(w, 0, 0), uint2(x, y - sf));
            if (y >= first && y < end) {
                out.write(original, uint2(x, y));
                if (p.x > 0) { bits = (w.x != 0 ? 1u : 0u) | (w.y != 0 ? 2u : 0u); }
            }
        }
        bitsOf[local.y * 32 + local.x] = bits;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (local.y != 0) { return; }
        const bool valid = x < width && block >= 0 && first + block * DF_ROWS < end;
        uint all = 0;
        for (int k = 0; k < DF_ROWS; ++k) { all |= bitsOf[k * 32 + local.x]; }
        if (valid) { flags.write(uint4(all), uint2(x, block)); }
        const uint listed = valid && all != 0 ? 1u : 0u;
        const uint before = simd_prefix_exclusive_sum(listed), total = simd_sum(listed);
        if (total == 0) { return; }
        uint base = 0;
        if (local.x == 0) {
            base = atomic_fetch_add_explicit(&control[0], total, memory_order_relaxed);
            const uint groups = (base + total + 63) / 64 - (base + 63) / 64;
            if (groups != 0) { atomic_fetch_add_explicit(&control[1], groups, memory_order_relaxed); }
        }
        base = simd_broadcast_first(base);
        if (listed != 0) { list[base + before] = uint(x) | (uint(block) << 16); }
    }
    kernel void defringe_flags(texture2d<half,access::read> scene [[texture(0)]], texture2d<half,access::write> out [[texture(2)]],
                               texture2d<uint,access::write> flags [[texture(3)]], texture2d<float,access::write> weights [[texture(4)]],
                               constant DefringeParams& P [[buffer(0)]], constant float* tables [[buffer(1)]],
                               device atomic_uint* control [[buffer(2)]], device uint* list [[buffer(3)]],
                               uint2 gid [[thread_position_in_grid]], uint2 group [[threadgroup_position_in_grid]],
                               uint2 local [[thread_position_in_threadgroup]]) {
        threadgroup uint bitsOf[32 * DF_ROWS];
        defringe_flags_impl<1>(scene, out, flags, weights, P, tables, control, list, gid, group, local, bitsOf);
    }
    kernel void defringe_flags_both(texture2d<half,access::read> scene [[texture(0)]], texture2d<half,access::write> out [[texture(2)]],
                                    texture2d<uint,access::write> flags [[texture(3)]], texture2d<float,access::write> weights [[texture(4)]],
                                    constant DefringeParams& P [[buffer(0)]], constant float* tables [[buffer(1)]],
                                    device atomic_uint* control [[buffer(2)]], device uint* list [[buffer(3)]],
                                    uint2 gid [[thread_position_in_grid]], uint2 group [[threadgroup_position_in_grid]],
                                    uint2 local [[thread_position_in_threadgroup]]) {
        threadgroup uint bitsOf[32 * DF_ROWS];
        defringe_flags_impl<2>(scene, out, flags, weights, P, tables, control, list, gid, group, local, bitsOf);
    }

    // One row of the scratch, DF_SPAN columns: each band's horizontal sum where the repair reads it, at a column with a flagged
    // block of the band within the band's reach of the row. The donors are shared across the stencil; the sums, a few lanes' work
    // in a typical threadgroup, are listed so whole SIMD groups take them.
    template <int B>
    void defringe_horizontal_impl(texture2d<float,access::read> scene, texture2d<float,access::write> sums,
                                  texture2d<uint,access::read> flags, texture2d<float,access::read> weights,
                                  constant DefringeParams& P, uint2 group, uint tid,
                                  threadgroup float3* d0, threadgroup float3* d1, threadgroup uint* items, threadgroup atomic_uint* count) {
        const bool purple0 = B == 2 || P.purpleRadius > 0;
        const float r0 = purple0 ? P.purpleRadius : P.greenRadius, r1 = P.greenRadius;
        const int h0 = int(ceil(r0)), h1 = B == 2 ? int(ceil(r1)) : 0;
        const int halo = max(h0, h1);
        const int width = int(scene.get_width());
        const int sf = int(P.scratchFirstRow);
        const int y = int(group.y) + sf;
        const int x0 = int(group.x) * DF_SPAN + int(tid);
        const int bandFirst = int(P.firstRow), bandLast = int(P.endRow) - 1;
        const int lo0 = max(bandFirst, y - h0), hi0 = min(bandLast, y + h0);
        const int lo1 = max(bandFirst, y - h1), hi1 = min(bandLast, y + h1);
        const int b0 = (lo0 - bandFirst) / DF_ROWS, e0 = lo0 <= hi0 ? (hi0 - bandFirst) / DF_ROWS : b0 - 1;
        const int b1 = (lo1 - bandFirst) / DF_ROWS, e1 = (B == 2 && lo1 <= hi1) ? (hi1 - bandFirst) / DF_ROWS : b1 - 1;
        const int bmin = B == 2 ? min(b0, b1) : b0, bmax = B == 2 ? max(e0, e1) : e0;
        if (tid == 0) { atomic_store_explicit(count, 0u, memory_order_relaxed); }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (x0 < width) {
            uint need = 0;
            for (int b = bmin; b <= bmax; ++b) {
                const uint bits = flags.read(uint2(x0, b)).r;
                need |= (b >= b0 && b <= e0 ? bits & 1u : 0u) | (b >= b1 && b <= e1 ? bits & 2u : 0u);
            }
            for (int band = 0; band < B; ++band) {
                if ((need & (1u << band)) != 0) {
                    items[atomic_fetch_add_explicit(count, 1u, memory_order_relaxed)] = tid | (uint(band) << 16);
                }
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        const uint listed = atomic_load_explicit(count, memory_order_relaxed);
        if (listed == 0) { return; }
        const int start = int(group.x) * DF_SPAN - halo;
        for (int i = int(tid); i < DF_SPAN + 2 * halo; i += DF_SPAN) {
            const int x = start + i;
            float3 a = float3(0), b = float3(0);
            if (x >= 0 && x < width) {
                const float3 p = yk(scene.read(uint2(x, y)).rgb);
                const float2 k = weights.read(uint2(x, y - sf)).xy;
                float e0 = 1-k.x;
                a = float3(e0, p.x>0 ? e0*p.yz/p.x : float2(0));
                if (B == 2) { float e1 = 1-k.y; b = float3(e1, p.x>0 ? e1*p.yz/p.x : float2(0)); }
            }
            d0[i] = a;
            if (B == 2) { d1[i] = b; }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint i = tid; i < listed; i += DF_SPAN) {
            const uint item = items[i];
            const int column = int(item & 0xffffu), band = int(item >> 16);
            const float r = band == 0 ? r0 : r1;
            const int hb = band == 0 ? h0 : h1;
            threadgroup float3* d = (B == 2 && band == 1) ? d1 : d0;
            const int centre = column + halo;
            // Each term in turn from the left, the reads four ahead.
            float3 sum = float3(0);
            int dx = -hb;
            for (; dx + 3 <= hb; dx += 4) {
                const float3 v0 = d[centre + dx], v1 = d[centre + dx + 1], v2 = d[centre + dx + 2], v3 = d[centre + dx + 3];
                sum+=max(0.0,r+1-abs(float(dx)))*v0;
                sum+=max(0.0,r+1-abs(float(dx + 1)))*v1;
                sum+=max(0.0,r+1-abs(float(dx + 2)))*v2;
                sum+=max(0.0,r+1-abs(float(dx + 3)))*v3;
            }
            for (; dx <= hb; ++dx) { sum+=max(0.0,r+1-abs(float(dx)))*d[centre + dx]; }
            sums.write(float4(sum, 0), uint2(int(group.x) * DF_SPAN + column, group.y + uint(band) * P.layerRows));
        }
    }
    kernel void defringe_horizontal(texture2d<float,access::read> scene [[texture(0)]],
                                    texture2d<float,access::write> sums [[texture(1)]],
                                    texture2d<uint,access::read> flags [[texture(3)]], texture2d<float,access::read> weights [[texture(4)]],
                                    constant DefringeParams& P [[buffer(0)]], threadgroup float3* donors [[threadgroup(0)]],
                                    uint2 group [[threadgroup_position_in_grid]], uint tid [[thread_index_in_threadgroup]]) {
        threadgroup uint items[DF_SPAN];
        threadgroup atomic_uint count;
        defringe_horizontal_impl<1>(scene, sums, flags, weights, P, group, tid, donors, donors, items, &count);
    }
    kernel void defringe_horizontal_both(texture2d<float,access::read> scene [[texture(0)]],
                                         texture2d<float,access::write> sums [[texture(1)]],
                                         texture2d<uint,access::read> flags [[texture(3)]], texture2d<float,access::read> weights [[texture(4)]],
                                         constant DefringeParams& P [[buffer(0)]],
                                         threadgroup float3* purple [[threadgroup(0)]], threadgroup float3* green [[threadgroup(1)]],
                                         uint2 group [[threadgroup_position_in_grid]], uint tid [[thread_index_in_threadgroup]]) {
        threadgroup uint items[2 * DF_SPAN];
        threadgroup atomic_uint count;
        defringe_horizontal_impl<2>(scene, sums, flags, weights, P, group, tid, purple, green, items, &count);
    }

    // One listed block: its column's 8 rows, each band's vertical sum over the rows within reach of each, every term in turn from
    // the top as for one row alone, the reads shared between the rows. Only pixels the repair changes are written over the copy.
    kernel void defringe_repair(texture2d<half,access::read> scene [[texture(0)]],
                                texture2d<float,access::read> sums [[texture(1)]],
                                texture2d<half,access::write> out [[texture(2)]],
                                texture2d<uint,access::read> flags [[texture(3)]], texture2d<float,access::read> weights [[texture(4)]],
                                constant DefringeParams& P [[buffer(0)]],
                                device const uint* control [[buffer(2)]], device const uint* list [[buffer(3)]],
                                uint index [[thread_position_in_grid]]) {
        if (index >= control[0]) { return; }
        const uint entry = list[index];
        const uint2 block(entry & 0xffffu, entry >> 16);
        const int x = int(block.x), height = int(scene.get_height());
        const int y0 = int(P.firstRow) + int(block.y) * DF_ROWS;
        const int end = int(P.endRow);
        const uint bits = flags.read(block).r;
        const int sf = int(P.scratchFirstRow);
        float3 acc0[DF_ROWS], acc1[DF_ROWS];
        for (uint band = 0; band < 2u; ++band) {
            float3 acc[DF_ROWS];
            for (int k = 0; k < DF_ROWS; ++k) { acc[k] = float3(0); }
            if ((bits & (1u << band)) != 0) {
                bool purple = band==0 && P.purpleRadius>0;
                float r = purple ? P.purpleRadius : P.greenRadius;
                int halo = int(ceil(r));
                const int layer = int(band * P.layerRows);
                const int lo = max(0, y0 - halo), hi = min(min(height, end + halo), y0 + DF_ROWS + halo);
                int j = lo;
                for (; j + 3 < hi; j += 4) {
                    float3 v[4];
                    for (int u = 0; u < 4; ++u) { v[u] = sums.read(uint2(x, j + u - sf + layer)).xyz; }
                    for (int u = 0; u < 4; ++u) {
                        for (int k = 0; k < DF_ROWS; ++k) {
                            const int dy = j + u - (y0 + k);
                            if (abs(dy) <= halo) { acc[k]+=max(0.0,r+1-abs(float(dy)))*v[u]; }
                        }
                    }
                }
                for (; j < hi; ++j) {
                    const float3 v = sums.read(uint2(x, j - sf + layer)).xyz;
                    for (int k = 0; k < DF_ROWS; ++k) {
                        const int dy = j - (y0 + k);
                        if (abs(dy) <= halo) { acc[k]+=max(0.0,r+1-abs(float(dy)))*v; }
                    }
                }
            }
            for (int k = 0; k < DF_ROWS; ++k) { if (band == 0) { acc0[k] = acc[k]; } else { acc1[k] = acc[k]; } }
        }
        for (int k = 0; k < DF_ROWS; ++k) {
            const int y = y0 + k;
            if (y >= end) { break; }
            const half4 original = scene.read(uint2(x, y));
            const float3 p = yk(float3(original.rgb));
            if (p.x<=0) { continue; }
            const float2 hw = weights.read(uint2(x, y - sf)).xy;
            const float hp = (bits & 1u) != 0 ? hw.x : 0.0f, hg = (bits & 2u) != 0 ? hw.y : 0.0f;
            float total=max(1.0,hp+hg);
            float2 change=float2(0);
            bool repaired=false;
            for (uint band = 0; band < 2u; ++band) {
                float h = band == 0 ? hp : hg;
                if (h==0) continue;
                bool purple = band==0 && P.purpleRadius>0;
                float r = purple ? P.purpleRadius : P.greenRadius;
                float3 sum = band == 0 ? acc0[k] : acc1[k];
                if (sum.x==0) continue;
                float m=1-pow(P.frontier,sum.x/((r+1)*(r+1)));
                float2 donor=P.donorColour*(sum.yz/sum.x)*p.x;
                change+=(h/total)*m*(donor-p.yz);
                repaired=true;
            }
            if (!repaired) { continue; }
            float2 k2=p.yz+change;
            float G=p.x-0.2627*k2.x-0.0593*k2.y;
            out.write(half4(half3(G+k2.x,G,G+k2.y),original.a),uint2(x, y));
        }
    }
    """#
}

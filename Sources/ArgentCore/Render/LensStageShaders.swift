extension ShaderSource {
    static let lensStage = """
    #include <metal_stdlib>
    using namespace metal;

    struct LensStageParams {
        float centreX, centreY, inverseRMax, inverseScale, limit;
        uint maps, firstRow;
    };

    static inline float ls_lookup(constant float* tables, uint row, float t) {
        const float x = min(t, 1.0f) * 960.0f;
        const uint i = min(uint(x), 959u);
        return mix(tables[row * 961 + i], tables[row * 961 + i + 1], x - float(i));
    }

    static inline float4 lw_weights(float t) {
        float t2 = t * t, t3 = t2 * t;
        return float4(-0.5f * t3 + t2 - 0.5f * t, 1.5f * t3 - 2.5f * t2 + 1.0f,
                      -1.5f * t3 + 2.0f * t2 + 0.5f * t, 0.5f * t3 - 0.5f * t2);
    }

    constexpr sampler ls_quads(coord::pixel, address::clamp_to_edge, filter::nearest);

    // Channel C of the Catmull-Rom sample whose 4 by 4 block starts a pixel before `base`, weighted `wx`, `wy`, with the limiter:
    // the block by four gathers, a 2 by 2 quad each, the edge pixel standing in past the frame's edge (a gather at a quad's centre
    // returns (x0, y1), (x1, y1), (x1, y0), (x0, y0)). The sum is the per-pixel read's, term for term, so the same bits, and a channel
    // whose sum lies within its inner four pixels skips the limiter's 16-pixel range, as the clamp to them would leave it.
    template <int C>
    static inline float ls_channel(texture2d<half, access::sample> frame, float2 base, float4 wx, float4 wy, float limit) {
        half4 a00, a10, a01, a11;
        #define LS_GATHER(K) \\
            a00 = frame.gather(ls_quads, base, int2(0), K); a10 = frame.gather(ls_quads, base + float2(2.0f, 0.0f), int2(0), K); \\
            a01 = frame.gather(ls_quads, base + float2(0.0f, 2.0f), int2(0), K); a11 = frame.gather(ls_quads, base + 2.0f, int2(0), K);
        if constexpr (C == 0) { LS_GATHER(component::x) } else if constexpr (C == 1) { LS_GATHER(component::y) } else { LS_GATHER(component::z) }
        #undef LS_GATHER
        const half s[4][4] = {{a00.w, a00.z, a10.w, a10.z}, {a00.x, a00.y, a10.x, a10.y},
                              {a01.w, a01.z, a11.w, a11.z}, {a01.x, a01.y, a11.x, a11.y}};
        float sum = 0.0f;
        for (int j = 0; j < 4; j++) {
            float row = 0.0f;
            for (int i = 0; i < 4; i++) {
                row += wx[i] * float(s[j][i]);
            }
            sum += wy[j] * row;
        }
        // The ranges are taken in half, where the pixels are: the least and greatest of them are the same values either way.
        const float lo4 = float(min(min(s[1][1], s[1][2]), min(s[2][1], s[2][2])));
        const float hi4 = float(max(max(s[1][1], s[1][2]), max(s[2][1], s[2][2])));
        if (sum < lo4 || sum > hi4) {
            half l16 = s[0][0], h16 = s[0][0];
            for (int j = 0; j < 4; j++) {
                for (int i = 0; i < 4; i++) { l16 = min(l16, s[j][i]); h16 = max(h16, s[j][i]); }
            }
            const float lo16 = float(l16), hi16 = float(h16);
            sum = hi16 - lo16 > limit * (abs(hi16) + abs(lo16)) ? clamp(sum, lo4, hi4) : sum;
        }
        return sum;
    }

    // Channel C read from where its map moves the pixel `v` from the centre, vignetting applied.
    template <int C>
    static inline float ls_mapped(texture2d<half, access::sample> frame, constant LensStageParams& P, constant float* tables,
                                  float2 v, float t) {
        const float2 c(P.centreX, P.centreY);
        const float2 p = c + v * (ls_lookup(tables, C, t) * P.inverseScale);
        const float2 base = floor(p);
        return ls_channel<C>(frame, base, lw_weights(p.x - base.x), lw_weights(p.y - base.y), P.limit)
            * ls_lookup(tables, 3, length(p - c) * P.inverseRMax);
    }

    // A pixel's three channels; with one map they share its position and weights, each channel taken on its own, as it is limited
    // on its own, so a pixel holds a third of the samples at once (2.2 ms against 2.5 with all three together at 7008 by 4672).
    kernel void lens_stage(texture2d<half, access::sample> frame [[texture(0)]],
                           texture2d<half, access::write> out [[texture(1)]],
                           constant LensStageParams& P [[buffer(0)]],
                           constant float* tables [[buffer(1)]], uint2 gid [[thread_position_in_grid]]) {
        const uint2 q(gid.x, gid.y + P.firstRow);
        const float2 c(P.centreX, P.centreY);
        const float2 v = float2(q) - c;
        const float t = length(v) * P.inverseRMax;
        float3 value;
        if (P.maps == 1) {
            const float2 p = c + v * (ls_lookup(tables, 1, t) * P.inverseScale);
            const float2 base = floor(p);
            const float4 wx = lw_weights(p.x - base.x), wy = lw_weights(p.y - base.y);
            value = float3(ls_channel<0>(frame, base, wx, wy, P.limit), ls_channel<1>(frame, base, wx, wy, P.limit),
                           ls_channel<2>(frame, base, wx, wy, P.limit)) * ls_lookup(tables, 3, length(p - c) * P.inverseRMax);
        } else {
            value = float3(ls_mapped<0>(frame, P, tables, v, t), ls_mapped<1>(frame, P, tables, v, t), ls_mapped<2>(frame, P, tables, v, t));
        }
        out.write(half4(half3(value), 1.0h), q);
    }
    """
}

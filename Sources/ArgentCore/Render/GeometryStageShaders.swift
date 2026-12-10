extension ShaderSource {
    /// `geometry_copy` moves whole texels through an integer map; `geometry_warp` resamples through a homography with
    /// `LensStage`'s clamped Catmull-Rom, supersampled 2 × 2 where the map shrinks the source by more than `threshold`, and fades
    /// to black over the texel past the source's edge.
    static let geometryStage = """
    #include <metal_stdlib>
    using namespace metal;

    struct GeometryCopyParams {
        int m00, m01, m10, m11, ox, oy;
        uint firstRow, pad;
    };

    struct GeometryWarpParams {
        float4 row0, row1, row2;
        float limit, threshold;
        uint firstRow, clampEdge;
        uint samples;               // 1 or 4 for every texel of an affine map, 0 to measure each (GeometryStage.uniformSamples)
    };

    kernel void geometry_copy(texture2d<half, access::read> frame [[texture(0)]],
                              texture2d<half, access::write> out [[texture(1)]],
                              constant GeometryCopyParams& P [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
        const uint2 q(gid.x, gid.y + P.firstRow);
        const int2 s(P.m00 * int(q.x) + P.m01 * int(q.y) + P.ox, P.m10 * int(q.x) + P.m11 * int(q.y) + P.oy);
        const int2 size(int(frame.get_width()), int(frame.get_height()));
        const bool inside = all(s >= int2(0)) && all(s < size);
        out.write(inside ? frame.read(uint2(s)) : half4(0.0h, 0.0h, 0.0h, 1.0h), q);
    }

    static inline float4 gw_weights(float t) {
        float t2 = t * t, t3 = t2 * t;
        return float4(-0.5f * t3 + t2 - 0.5f * t, 1.5f * t3 - 2.5f * t2 + 1.0f,
                      -1.5f * t3 + 2.0f * t2 + 0.5f * t, 0.5f * t3 - 0.5f * t2);
    }

    constexpr sampler gw_quads(coord::pixel, address::clamp_to_edge, filter::nearest);

    // Channel C of the clamped Catmull-Rom whose 4 by 4 block starts a texel before `base`, weighted `wx`, `wy`, with its limiter:
    // the block by four gathers of 2 by 2 quads, the edge texel standing in past the source's edge as the read's clamp has it (a
    // gather at a quad's centre returns (x0, y1), (x1, y1), (x1, y0), (x0, y0)), summed term for term as reading each texel sums
    // it. A channel whose sum lies within its inner four texels skips the limiter's 16-texel range, as the clamp to them leaves
    // it; each channel on its own, as the limiter takes them, so a thread holds a third of the samples at once.
    template <int C>
    static inline float gw_channel(texture2d<half, access::sample> frame, float2 base, float4 wx, float4 wy, float limit) {
        half4 a00, a10, a01, a11;
        #define GW_GATHER(K) \
            a00 = frame.gather(gw_quads, base, int2(0), K); a10 = frame.gather(gw_quads, base + float2(2.0f, 0.0f), int2(0), K); \
            a01 = frame.gather(gw_quads, base + float2(0.0f, 2.0f), int2(0), K); a11 = frame.gather(gw_quads, base + 2.0f, int2(0), K);
        if constexpr (C == 0) { GW_GATHER(component::x) } else if constexpr (C == 1) { GW_GATHER(component::y) } else { GW_GATHER(component::z) }
        #undef GW_GATHER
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
        // The ranges are taken in half, where the texels are: the least and greatest of them are the same values either way.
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

    // One sample at source texel coordinates `p` (texel centres at integers): the clamped Catmull-Rom, its limiter, and the
    // coverage of the source there, which falls from 1 at the edge texels' centres to 0 a texel past them unless `clampEdge`
    // clamps reduced-preview border rounding within the small edge margin to full coverage.
    static inline float3 gw_sample(texture2d<half, access::sample> frame, float2 p, float limit, bool clampEdge) {
        const float2 last(float(frame.get_width()) - 1.0f, float(frame.get_height()) - 1.0f);
        const float2 outside = max(-p, p - last);
        const float maxOutside = max(outside.x, outside.y);
        const bool clamped = clampEdge && maxOutside <= 3.5f;
        const float coverage = clamped ? 1.0f : clamp(1.0f - maxOutside, 0.0f, 1.0f);
        if (coverage <= 0.0f) { return float3(0.0f); }
        const float2 c = clamped ? clamp(p, float2(0.0f), last) : clamp(p, float2(-1.0f), last + 1.0f);
        const float2 base = floor(c);
        const float4 wx = gw_weights(c.x - base.x), wy = gw_weights(c.y - base.y);
        return float3(gw_channel<0>(frame, base, wx, wy, limit), gw_channel<1>(frame, base, wx, wy, limit),
                      gw_channel<2>(frame, base, wx, wy, limit)) * coverage;
    }

    // Past the horizon (a depth at or below zero) a point has no source: it lands far outside, where the coverage is zero.
    static inline float2 gw_map(constant GeometryWarpParams& P, float2 o) {
        const float3 x(o, 1.0f);
        const float3 h(dot(P.row0.xyz, x), dot(P.row1.xyz, x), dot(P.row2.xyz, x));
        return h.z > 1e-6f ? h.xy / h.z - 0.5f : float2(-1.0e6f);
    }

    kernel void geometry_warp(texture2d<half, access::sample> frame [[texture(0)]],
                              texture2d<half, access::write> out [[texture(1)]],
                              constant GeometryWarpParams& P [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
        const uint2 q(gid.x, gid.y + P.firstRow);
        const float2 o = float2(q) + 0.5f;
        const float3 x(o, 1.0f);
        const bool clampEdge = P.clampEdge != 0u;
        if (P.samples == 1u) {
            // An affine map: its depth is 1 everywhere, so h.xy is the point, and the host has measured the one Jacobian.
            const float2 p(dot(P.row0.xyz, x), dot(P.row1.xyz, x));
            out.write(half4(half3(gw_sample(frame, p - 0.5f, P.limit, clampEdge)), 1.0h), q);
            return;
        }
        const float3 h(dot(P.row0.xyz, x), dot(P.row1.xyz, x), dot(P.row2.xyz, x));
        if (h.z <= 1e-6f) { out.write(half4(0.0h, 0.0h, 0.0h, 1.0h), q); return; }
        const float2 p = h.xy / h.z;
        // The map's Jacobian here, and its larger singular value: how many source texels one output texel spans at most.
        const float2 dx = (float2(P.row0.x, P.row1.x) - p * P.row2.x) / h.z;
        const float2 dy = (float2(P.row0.y, P.row1.y) - p * P.row2.y) / h.z;
        const float largest = 0.5f * (length(float2(dx.x + dy.y, dx.y - dy.x))
                                      + length(float2(dx.x - dy.y, dx.y + dy.x)));
        float3 value;
        if (P.samples == 4u || (P.samples == 0u && largest > P.threshold)) {
            value = 0.25f * (gw_sample(frame, gw_map(P, o + float2(-0.25f, -0.25f)), P.limit, clampEdge)
                             + gw_sample(frame, gw_map(P, o + float2(0.25f, -0.25f)), P.limit, clampEdge)
                             + gw_sample(frame, gw_map(P, o + float2(-0.25f, 0.25f)), P.limit, clampEdge)
                             + gw_sample(frame, gw_map(P, o + float2(0.25f, 0.25f)), P.limit, clampEdge));
        } else {
            value = gw_sample(frame, p - 0.5f, P.limit, clampEdge);
        }
        out.write(half4(half3(value), 1.0h), q);
    }
    """
}

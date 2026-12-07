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

    // One sample at source texel coordinates `p` (texel centres at integers): the clamped Catmull-Rom, its limiter, and the
    // coverage of the source there, which falls from 1 at the edge texels' centres to 0 a texel past them unless `clampEdge`
    // clamps reduced-preview border rounding within the small edge margin to full coverage.
    static inline float3 gw_sample(texture2d<half, access::read> frame, float2 p, float limit, bool clampEdge) {
        const float2 last(float(frame.get_width()) - 1.0f, float(frame.get_height()) - 1.0f);
        const float2 outside = max(-p, p - last);
        const float maxOutside = max(outside.x, outside.y);
        const bool clamped = clampEdge && maxOutside <= 3.5f;
        const float coverage = clamped ? 1.0f : clamp(1.0f - maxOutside, 0.0f, 1.0f);
        if (coverage <= 0.0f) { return float3(0.0f); }
        const float2 c = clamped ? clamp(p, float2(0.0f), last) : clamp(p, float2(-1.0f), last + 1.0f);
        const float2 base = floor(c);
        const float4 wx = gw_weights(c.x - base.x), wy = gw_weights(c.y - base.y);
        const int2 edge(int(last.x), int(last.y));
        float3 sum = float3(0.0f), lo16 = float3(INFINITY), hi16 = float3(-INFINITY), lo4 = float3(INFINITY), hi4 = float3(-INFINITY);
        for (int j = 0; j < 4; j++) {
            float3 row = float3(0.0f);
            for (int i = 0; i < 4; i++) {
                const float3 s = float3(frame.read(uint2(clamp(int2(base) - 1 + int2(i, j), int2(0), edge))).rgb);
                row += wx[i] * s;
                lo16 = min(lo16, s); hi16 = max(hi16, s);
                if (i >= 1 && i <= 2 && j >= 1 && j <= 2) { lo4 = min(lo4, s); hi4 = max(hi4, s); }
            }
            sum += wy[j] * row;
        }
        sum = select(sum, clamp(sum, lo4, hi4), hi16 - lo16 > limit * (abs(hi16) + abs(lo16)));
        return sum * coverage;
    }

    // Past the horizon (a depth at or below zero) a point has no source: it lands far outside, where the coverage is zero.
    static inline float2 gw_map(constant GeometryWarpParams& P, float2 o) {
        const float3 x(o, 1.0f);
        const float3 h(dot(P.row0.xyz, x), dot(P.row1.xyz, x), dot(P.row2.xyz, x));
        return h.z > 1e-6f ? h.xy / h.z - 0.5f : float2(-1.0e6f);
    }

    kernel void geometry_warp(texture2d<half, access::read> frame [[texture(0)]],
                              texture2d<half, access::write> out [[texture(1)]],
                              constant GeometryWarpParams& P [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
        const uint2 q(gid.x, gid.y + P.firstRow);
        const float2 o = float2(q) + 0.5f;
        const float3 x(o, 1.0f);
        const float3 h(dot(P.row0.xyz, x), dot(P.row1.xyz, x), dot(P.row2.xyz, x));
        if (h.z <= 1e-6f) { out.write(half4(0.0h, 0.0h, 0.0h, 1.0h), q); return; }
        const float2 p = h.xy / h.z;
        // The map's Jacobian here, and its larger singular value: how many source texels one output texel spans at most.
        const float2 dx = (float2(P.row0.x, P.row1.x) - p * P.row2.x) / h.z;
        const float2 dy = (float2(P.row0.y, P.row1.y) - p * P.row2.y) / h.z;
        const float largest = 0.5f * (length(float2(dx.x + dy.y, dx.y - dy.x))
                                      + length(float2(dx.x - dy.y, dx.y + dy.x)));
        const bool clampEdge = P.clampEdge != 0u;
        float3 value;
        if (largest > P.threshold) {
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

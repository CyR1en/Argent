extension ShaderSource {
    /// `BracketMerge`'s kernels, compiled into a library of their own so the render's library, and the bytes it
    /// renders, stay as they are.
    ///
    /// Every texture is in the base's geometry unless named for the member. A member is read where `toMember`
    /// sends a base pixel's centre, in normalised coordinates, origin at the texture's origin; one whose fit is
    /// exact identity is read at the base pixel itself, never resampled.
    static let bracketMerge = #"""
    #include <metal_stdlib>
    using namespace metal;

    struct MergeConstants {
        float4 basis0;      // BracketMerge.clipBasis, rows: the camera's channels, in green's decode units
        float4 basis1;
        float4 basis2;
        float4 noiseLuma;   // luminance per camera channel, through the basis' inverse
        float var0;         // the base's luminance variance at black, a common scale for the weights
        float baseShot;     // the base's shot noise variance per unit of decoded light
        float baseRead;     // read noise variance per camera channel at the base's exposure
        float baseRampLow;  // the base's trust ramp, decode units
        float baseRampHigh;
        float inconsistentRatio;
        float holdsSNR;
        uint gridWidth;
        uint gridHeight;
        uint alignmentRadius;
        float noiseArea;    // area of one independent noise sample in decode pixels
        float detailTolerance;
        uint learned;
    };

    struct MergeMember {
        float4 h0;          // toMember, rows
        float4 h1;
        float4 h2;
        float gain;         // 2^-stops: the member's light at the base's exposure
        float rampLow;      // where this member's trust starts to fall and where it is gone, its own decode units
        float rampHigh;
        float predictLow;   // the same over the darkest member's light at the base's exposure
        float predictHigh;
        float shot;         // the member's shot and read noise in the same units as baseShot and baseRead
        float read;
        float darkness;     // 1 for the darkest member, 2 for the next, as a fallback's rank
        int radius;         // the clip's reach, in decode pixels
        uint identity;
        uint usesReference;
        uint keeps;
        uint isBase;
    };

    static inline float3 camera(float3 rgb, constant MergeConstants& k) {
        return float3(dot(k.basis0.xyz, rgb), dot(k.basis1.xyz, rgb), dot(k.basis2.xyz, rgb));
    }

    static inline float peak(float3 c) {
        return max(max(c.x, c.y), c.z);
    }

    static inline float clip_level(float3 rgb, constant MergeConstants& k) {
        return peak(camera(rgb, k));
    }

    static inline float luma(float3 rgb) {
        return dot(rgb, float3(0.2627f, 0.6780f, 0.0593f));
    }

    static inline float ramp(float level, float low, float high) {
        return 1.0f - smoothstep(low, high, level);
    }

    /// At the same exposure, compare only up to the first clip. Beyond it, one
    /// decode may be reconstructing a real highlight.
    static inline bool clip_conflict(float a, float b, float2 limits, float ratio) {
        float high = min(max(a, b), limits.y);
        return high >= limits.x && min(a, b) < high * ratio;
    }

    /// Give a clipped outline the same alignment allowance as the cell means.
    /// One pixel can span half a preview cell. Exclude a whole region only if
    /// the conflict persists across the nearby base pixels.
    static inline bool moved_at_clip(texture2d<float, access::read> base, uint2 p, uint2 size,
                                     float level, float other, float2 limits, constant MergeConstants& k) {
        if (!clip_conflict(level, other, limits, k.inconsistentRatio)) return false;
        uint2 start = p - min(p, uint2(k.alignmentRadius));
        uint2 end = min(size - 1, p + k.alignmentRadius);
        for (uint y = start.y; y <= end.y; y++) {
            for (uint x = start.x; x <= end.x; x++) {
                if (x == p.x && y == p.y) continue;
                float neighbor = clip_level(base.read(uint2(x, y)).rgb, k);
                if (!clip_conflict(neighbor, other, limits, k.inconsistentRatio)) return false;
            }
        }
        return true;
    }

    /// Per-channel variance at the base's exposure of a pixel whose camera channels read `cam` there.
    static inline float3 channel_variance(float3 cam, constant MergeMember& m) {
        return m.shot * max(cam, 0.0f) + m.read;
    }

    static inline float luma_variance(float3 v, constant MergeConstants& k) {
        return dot(k.noiseLuma.xyz * k.noiseLuma.xyz, v);
    }

    /// Luminance and camera-channel energy. Two distinct colors can have identical luminance.
    static inline float2 energy(float y, float3 cam) {
        return float2(y * y, dot(cam, cam));
    }

    static inline float2 noise_energy(float3 variance, constant MergeConstants& k) {
        return float2(luma_variance(variance, k), variance.x + variance.y + variance.z);
    }

    /// The means used to detect movement can agree exactly across a blurred edge. Measure
    /// the energy of the aligned differences as well, allowing for noise in both exposures.
    static inline float detail_mismatch(float3 light, float3 other, float2 error2, float2 signal2, float count,
                                        constant MergeConstants& k, constant MergeMember& m) {
        float3 cam = max(camera(light, k), 0.0f);
        float read = k.baseRead + m.read;
        float3 shot = (k.baseShot + m.shot) * cam;
        float2 tolerance = k.detailTolerance * k.detailTolerance * signal2 / count;
        // With independent noise on the Sony sample at ISO 250 and 5000, RAW 9's
        // midtone noise was at most about 0.7 of the sensor's standard deviation.
        // Allow half the shot variance but keep the full read noise floor near black.
        float3 pixelVariance = read + (k.learned != 0 ? 0.5f * shot : shot);
        float2 pixelNoise = min(1.0f, k.noiseArea) * noise_energy(pixelVariance, k);
        float2 pixelRatio = (error2 / count) / max(pixelNoise + tolerance, 1e-30f);
        // Noise averages down across the cell. A displaced edge can leave a consistent
        // offset even when each pixel's error is small, especially at high ISO. Allow
        // twice the predicted variance of the mean for correlation beyond a Bayer quad.
        float3 delta = light - other;
        float2 meanNoise = min(1.0f, k.noiseArea / count) * noise_energy(read + shot, k);
        float2 meanRatio = energy(luma(delta), camera(delta, k)) / max(2.0f * meanNoise + tolerance, 1e-30f);
        float2 ratio = max(pixelRatio, meanRatio);
        // A cell contributes at least a quarter of the interpolated value inside it.
        // At 64 even that corner gives a weight below 1/256. Bound the reach of outliers.
        return clamp(max(ratio.x, ratio.y) - 1.0f, 0.0f, 64.0f);
    }

    static inline float lanczos3(float x) {
        x = fabs(x);
        if (x < 1e-5f) return 1.0f;
        if (x >= 3.0f) return 0.0f;
        float px = M_PI_F * x;
        return 3.0f * sin(px) * sin(px / 3.0f) / (px * px);
    }

    /// Lanczos-3 at texel coordinates `c` (a texel's centre is a whole number), clamped to the four nearest
    /// texels' range so an edge in linear light rings into no halo.
    static inline float3 lanczos(texture2d<float, access::read> t, float2 c) {
        int w = int(t.get_width()), h = int(t.get_height());
        int2 o = int2(floor(c));
        float2 f = c - float2(o);
        float wx[6], wy[6];
        float sx = 0, sy = 0;
        for (int i = 0; i < 6; i++) {
            wx[i] = lanczos3(f.x - float(i - 2)); sx += wx[i];
            wy[i] = lanczos3(f.y - float(i - 2)); sy += wy[i];
        }
        float3 sum = 0, lo = float3(INFINITY), hi = float3(-INFINITY);
        for (int j = 0; j < 6; j++) {
            int y = clamp(o.y + j - 2, 0, h - 1);
            float3 row = 0;
            for (int i = 0; i < 6; i++) {
                int x = clamp(o.x + i - 2, 0, w - 1);
                float3 v = t.read(uint2(x, y)).rgb;
                row += wx[i] * v;
                if ((i == 2 || i == 3) && (j == 2 || j == 3)) { lo = min(lo, v); hi = max(hi, v); }
            }
            sum += wy[j] * row;
        }
        return clamp(sum / (sx * sy), lo, hi);
    }

    /// Where a base pixel falls in the member, in its texel coordinates, and whether it falls inside it.
    static inline float2 to_member(uint2 gid, uint2 baseSize, uint2 memberSize, constant MergeMember& m, thread bool& inside) {
        float2 p = (float2(gid) + 0.5f) / float2(baseSize);
        float3 hp = float3(p, 1.0f);
        float z = dot(m.h2.xyz, hp);
        float2 q = float2(dot(m.h0.xyz, hp), dot(m.h1.xyz, hp)) / z;
        inside = z > 0 && q.x >= 0 && q.x <= 1 && q.y >= 0 && q.y <= 1;
        return q * float2(memberSize) - 0.5f;
    }

    /// The member's pixel for a base pixel: read where it is, or resampled where the fit sends it.
    static inline float3 fetch(texture2d<float, access::read> member, uint2 gid, uint2 baseSize,
                               constant MergeMember& m, thread bool& inside, thread float2& c) {
        if (m.identity != 0) {
            inside = true;
            c = float2(gid);
            return member.read(gid).rgb;
        }
        uint2 size = uint2(member.get_width(), member.get_height());
        c = to_member(gid, baseSize, size, m, inside);
        return inside ? lanczos(member, c) : float3(0);
    }

    /// A member's trust at texel coordinates `c`: the least of the row minima over the clip's reach, taken
    /// over the nearest texel, or the four nearest where the member is resampled.
    static inline float own_trust(texture2d<float, access::read> rows, float2 c, constant MergeMember& m) {
        int w = int(rows.get_width()), h = int(rows.get_height());
        int2 o = m.identity != 0 ? int2(c) : int2(floor(c));
        int spanX = m.identity != 0 ? 0 : 1;
        int spanY = m.identity != 0 ? 0 : 1;
        float t = 1;
        for (int dy = -m.radius; dy <= m.radius + spanY; dy++) {
            int y = clamp(o.y + dy, 0, h - 1);
            for (int dx = 0; dx <= spanX; dx++) {
                int x = clamp(o.x + dx, 0, w - 1);
                t = min(t, rows.read(uint2(x, y)).r);
            }
        }
        return t;
    }

    kernel void merge_clear(device float4* acc [[buffer(0)]], constant uint& count [[buffer(1)]],
                            uint gid [[thread_position_in_grid]]) {
        if (gid >= count) return;
        acc[gid] = float4(0, 0, 0, -1e30f);
    }

    /// Each pixel's trust in its own light, the least over the clip's reach along its row.
    kernel void merge_trust_rows(texture2d<float, access::read> member [[texture(0)]],
                                 texture2d<float, access::write> rows [[texture(1)]],
                                 constant MergeConstants& k [[buffer(0)]],
                                 constant MergeMember& m [[buffer(1)]],
                                 uint2 gid [[thread_position_in_grid]]) {
        int w = int(member.get_width()), h = int(member.get_height());
        if (int(gid.x) >= w || int(gid.y) >= h) return;
        float t = 1;
        for (int dx = -m.radius; dx <= m.radius; dx++) {
            int x = clamp(int(gid.x) + dx, 0, w - 1);
            t = min(t, ramp(clip_level(member.read(uint2(x, gid.y)).rgb, k), m.rampLow, m.rampHigh));
        }
        rows.write(float4(t), gid);
    }

    /// The base's trust in its own light, the least of its row minima over the clip's reach along its column.
    kernel void merge_trust_columns(texture2d<float, access::read> rows [[texture(0)]],
                                    texture2d<float, access::write> trust [[texture(1)]],
                                    constant MergeMember& b [[buffer(0)]],
                                    uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= trust.get_width() || gid.y >= trust.get_height()) return;
        trust.write(float4(own_trust(rows, float2(gid), b)), gid);
    }

    /// The base, cell by cell: its mean light, how many of its pixels it holds well, and how steeply its light
    /// changes at each pixel across and along.
    kernel void merge_base_cells(texture2d<float, access::read> base [[texture(0)]],
                                 texture2d<float, access::write> cells [[texture(1)]],
                                 device float4* stats [[buffer(0)]],
                                 constant MergeConstants& k [[buffer(1)]],
                                 constant MergeMember& b [[buffer(2)]],
                                 uint2 cell [[thread_position_in_grid]]) {
        if (cell.x >= k.gridWidth || cell.y >= k.gridHeight) return;
        uint w = base.get_width(), h = base.get_height();
        uint x0 = (cell.x * w + k.gridWidth - 1) / k.gridWidth, x1 = ((cell.x + 1) * w + k.gridWidth - 1) / k.gridWidth;
        uint y0 = (cell.y * h + k.gridHeight - 1) / k.gridHeight, y1 = ((cell.y + 1) * h + k.gridHeight - 1) / k.gridHeight;
        float3 sum = 0, change = 0;
        float n = 0, holds = 0;
        for (uint y = y0; y < y1; y++) {
            for (uint x = x0; x < x1; x++) {
                float3 v = base.read(uint2(x, y)).rgb;
                float3 cam = camera(v, k);
                sum += v;
                n += 1;
                // Along each axis the steeper side: how far the light can move under a pixel's misalignment either way.
                float3 left = base.read(uint2(x > 0 ? x - 1 : 0, y)).rgb, right = base.read(uint2(min(x + 1, w - 1), y)).rgb;
                float3 below = base.read(uint2(x, y > 0 ? y - 1 : 0)).rgb, above = base.read(uint2(x, min(y + 1, h - 1))).rgb;
                change += max(abs(right - v), abs(v - left)) + max(abs(above - v), abs(v - below));
                float y2 = luma(v);
                float var = luma_variance(channel_variance(cam, b), k);
                // A partially trusted base still locates an edge against the sky.
                if (peak(cam) < k.baseRampHigh && y2 * y2 >= k.holdsSNR * k.holdsSNR * var) holds += 1;
            }
        }
        uint i = cell.y * k.gridWidth + cell.x;
        stats[i] = float4(sum, n);
        stats[k.gridWidth * k.gridHeight + i] = float4(holds, 0, 0, 0);
        stats[2 * k.gridWidth * k.gridHeight + i] = float4(change, 0);
        cells.write(float4(n > 0 ? sum / n : float3(0), 0), cell);
    }

    /// A member against the base, cell by cell, at the base's exposure: the sums of both over the pixels both
    /// trust whole (their own clip's reach included) and each says the other holds, how many pixels it covers,
    /// how many disagree near a clip, and how many it holds well.
    kernel void merge_member_cells(texture2d<float, access::read> base [[texture(0)]],
                                   texture2d<float, access::read> member [[texture(1)]],
                                   texture2d<float, access::read> baseTrust [[texture(2)]],
                                   texture2d<float, access::read> rows [[texture(3)]],
                                   texture2d<half, access::read_write> cells [[texture(4)]],
                                   device float4* stats [[buffer(0)]],
                                   constant MergeConstants& k [[buffer(1)]],
                                   constant MergeMember& m [[buffer(2)]],
                                   uint2 cell [[thread_position_in_grid]]) {
        if (cell.x >= k.gridWidth || cell.y >= k.gridHeight) return;
        uint w = base.get_width(), h = base.get_height();
        uint2 size = uint2(w, h);
        uint x0 = (cell.x * w + k.gridWidth - 1) / k.gridWidth, x1 = ((cell.x + 1) * w + k.gridWidth - 1) / k.gridWidth;
        uint y0 = (cell.y * h + k.gridHeight - 1) / k.gridHeight, y1 = ((cell.y + 1) * h + k.gridHeight - 1) / k.gridHeight;
        float3 sumB = 0, sumM = 0;
        float both = 0, n = 0, disagree = 0, holds = 0;
        float2 error2 = 0, signal2 = 0;
        float2 limits = min(float2(k.baseRampLow, k.baseRampHigh), float2(m.predictLow, m.predictHigh));
        for (uint y = y0; y < y1; y++) {
            for (uint x = x0; x < x1; x++) {
                bool inside;
                float2 c;
                float3 v = fetch(member, uint2(x, y), size, m, inside, c);
                if (!inside) continue;
                float3 b = base.read(uint2(x, y)).rgb;
                float3 g = v * m.gain;
                // Each frame's own clip level, and each one's light as the other would read it.
                float3 camB = camera(b, k), camM = camera(v, k);
                float levelB = peak(camB), levelM = peak(camM);
                float baseSays = levelB / m.gain, memberSays = levelM * m.gain;
                n += 1;
                bool baseTrusts = baseTrust.read(uint2(x, y)).r >= 1.0f, memberTrusts = own_trust(rows, c, m) >= 1.0f;
                float yg = luma(g);
                if (baseTrusts && memberTrusts && memberSays <= k.baseRampLow && baseSays <= m.rampLow) {
                    sumB += b; sumM += g; both += 1;
                    float yb = luma(b);
                    error2 += energy(yb - yg, camB - camM * m.gain);
                    signal2 += energy(yb, camB);
                }
                if (moved_at_clip(base, uint2(x, y), size, levelB, memberSays, limits, k)) disagree += 1;
                float var = luma_variance(channel_variance(camM * m.gain, m), k);
                if (levelM <= m.rampLow && yg * yg >= k.holdsSNR * k.holdsSNR * var) holds += 1;
            }
        }
        uint i = cell.y * k.gridWidth + cell.x, count = k.gridWidth * k.gridHeight;
        stats[i] = float4(sumB, both);
        stats[count + i] = float4(sumM, n);
        stats[2 * count + i] = float4(disagree, 0, holds, 0);
        // RGB holds the base's mean throughout. Alpha belongs to just this member.
        float mismatch = both > 0 ? detail_mismatch(sumB / both, sumM / both, error2, signal2, both, k, m) : 0.0f;
        cells.write(half4(cells.read(cell).rgb, half(mismatch)), cell);
    }

    /// The darkest member's clip level at the base's exposure, where it covers the base and did not move.
    kernel void merge_reference_levels(texture2d<float, access::read> member [[texture(0)]],
                                       texture2d<float, access::write> reference [[texture(1)]],
                                       texture2d<float, access::sample> keep [[texture(2)]],
                                       constant MergeConstants& k [[buffer(0)]],
                                       constant MergeMember& m [[buffer(1)]],
                                       uint2 gid [[thread_position_in_grid]]) {
        uint2 size = uint2(reference.get_width(), reference.get_height());
        if (gid.x >= size.x || gid.y >= size.y) return;
        constexpr sampler smooth(coord::normalized, address::clamp_to_edge, filter::linear);
        bool inside;
        float2 c;
        float3 v = fetch(member, gid, size, m, inside, c);
        float2 p = (float2(gid) + 0.5f) / float2(size);
        bool kept = m.keeps == 0 || keep.sample(smooth, p).r > 0.5f;
        reference.write(float4(inside && kept ? clip_level(v * m.gain, k) : 0.0f), gid);
    }

    /// The greatest of `source` over the clip's reach, along rows or columns.
    kernel void merge_reach_max(texture2d<float, access::read> source [[texture(0)]],
                                texture2d<float, access::write> destination [[texture(1)]],
                                constant int& radius [[buffer(0)]],
                                constant uint& vertical [[buffer(1)]],
                                uint2 gid [[thread_position_in_grid]]) {
        int w = int(source.get_width()), h = int(source.get_height());
        if (int(gid.x) >= w || int(gid.y) >= h) return;
        float v = 0;
        for (int d = -radius; d <= radius; d++) {
            int2 at = vertical != 0 ? int2(gid.x, clamp(int(gid.y) + d, 0, h - 1)) : int2(clamp(int(gid.x) + d, 0, w - 1), gid.y);
            v = max(v, source.read(uint2(at)).r);
        }
        destination.write(float4(v), gid);
    }

    /// Adds one member's light, at the base's exposure, by its weight. A pixel no member
    /// has weight for yet keeps the darkest pixel seen.
    kernel void merge_accumulate(texture2d<float, access::read> member [[texture(0)]],
                                 texture2d<float, access::read> rows [[texture(1)]],
                                 texture2d<float, access::read> reference [[texture(2)]],
                                 texture2d<float, access::sample> keep [[texture(3)]],
                                 texture2d<float, access::sample> baseCells [[texture(4)]],
                                 texture2d<float, access::read> baseTrust [[texture(5)]],
                                 device float4* acc [[buffer(0)]],
                                 constant MergeConstants& k [[buffer(1)]],
                                 constant MergeMember& m [[buffer(2)]],
                                 device atomic_uint* gave [[buffer(3)]],
                                 constant uint2& size [[buffer(4)]],
                                 uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= size.x || gid.y >= size.y) return;
        constexpr sampler smooth(coord::normalized, address::clamp_to_edge, filter::linear);
        bool inside;
        float2 c;
        float3 v = fetch(member, gid, size, m, inside, c);
        bool gives = false;
        if (inside) {
            float2 p = (float2(gid) + 0.5f) / float2(size);
            float3 g = v * m.gain;
            float trust = own_trust(rows, c, m);
            float level = m.usesReference != 0 ? reference.read(gid).r : clip_level(g, k);
            if (m.usesReference != 0) trust *= ramp(level, m.predictLow, m.predictHigh);
            float keepWeight = m.keeps != 0 ? keep.sample(smooth, p).r : 1.0f;
            trust *= keepWeight;
            float4 cell = baseCells.sample(smooth, p);
            if (m.isBase == 0) {
                // Interpolate the mismatch before turning it into a weight. Otherwise a flat
                // neighbor washes out isolated detail near the edge of a cell.
                float agreement = 1.0f / (1.0f + cell.a * cell.a);
                // Never use a clipped or recovered base to veto the exposure that held the highlight.
                float reliable = baseTrust.read(gid).r * ramp(level, k.baseRampLow, k.baseRampHigh);
                trust *= mix(1.0f, agreement, reliable);
            }
            float3 cam = camera(cell.rgb, k);
            float precision = k.var0 / max(luma_variance(channel_variance(cam, m), k), 1e-30f);
            // RAW 9 denoises before the merge. Its noise varies less between exposures
            // than the sensor model predicts, so temper the inverse-variance ratio.
            float w = trust * (k.learned != 0 ? sqrt(precision) : precision);
            uint i = gid.y * size.x + gid.x;
            float4 a = acc[i];
            if (w > 1e-20f) {
                a = a.w > 0 ? a + float4(w * g, w) : float4(w * g, w);
                gives = true;
            } else if (keepWeight > 0.5f && a.w <= 0 && -a.w > m.darkness) {
                a = float4(g, -m.darkness);
                gives = true;
            }
            acc[i] = a;
        }
        if (m.isBase == 0 && simd_any(gives) && simd_is_first()) atomic_store_explicit(gave, 1u, memory_order_relaxed);
    }

    /// The weighted mean, or the fallback pixel where no member had weight, with the base's alpha.
    kernel void merge_finish(device const float4* acc [[buffer(0)]],
                             texture2d<float, access::read> base [[texture(0)]],
                             texture2d<half, access::write> out [[texture(1)]],
                             texture2d<float, access::read> baseTrust [[texture(2)]],
                             texture2d<float, access::read> reference [[texture(3)]],
                             constant MergeConstants& k [[buffer(1)]],
                             uint2 gid [[thread_position_in_grid]]) {
        uint w = out.get_width(), h = out.get_height();
        if (gid.x >= w || gid.y >= h) return;
        float4 a = acc[gid.y * w + gid.x];
        float3 rgb = a.w > 0 ? a.rgb / a.w : a.rgb;
        float4 b = base.read(gid);
        // Beside a clip even a tiny weight can win outright when the base has zero weight.
        float clipped = 1.0f - baseTrust.read(gid).r * ramp(reference.read(gid).r, k.baseRampLow, k.baseRampHigh);
        if (clipped > 0.0f) {
            float levelB = clip_level(b.rgb, k), levelM = clip_level(rgb, k);
            // Test the original levels first. Capping a displaced sky can make it
            // indistinguishable from a midtone at the edge of the subject.
            if (clip_conflict(levelB, levelM, float2(k.baseRampLow, k.baseRampHigh), k.inconsistentRatio)) {
                rgb = b.rgb;
            } else {
                // Feather smaller disagreements only below the range where the base
                // might have reconstructed a real highlight.
                float limit = k.baseRampHigh * k.inconsistentRatio;
                float lb = min(levelB, limit), lm = min(levelM, limit);
                float ratio = min(lb, lm) / max(max(lb, lm), 1e-6f);
                float match = smoothstep(k.inconsistentRatio, 1.0f, ratio);
                rgb = mix(rgb, b.rgb, clipped * (1.0f - match));
            }
        }
        out.write(half4(float4(rgb, b.a)), gid);
    }

    /// Lays one member, at the base's exposure, over a moved region, through its feathered mask.
    kernel void merge_paint(texture2d<float, access::read> member [[texture(0)]],
                            texture2d<half, access::read_write> out [[texture(1)]],
                            texture2d<float, access::sample> mask [[texture(2)]],
                            constant MergeMember& m [[buffer(0)]],
                            uint2 gid [[thread_position_in_grid]]) {
        uint2 size = uint2(out.get_width(), out.get_height());
        if (gid.x >= size.x || gid.y >= size.y) return;
        constexpr sampler smooth(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 p = (float2(gid) + 0.5f) / float2(size);
        float amount = mask.sample(smooth, p).r;
        if (amount <= 0) return;
        bool inside;
        float2 c;
        float3 v = fetch(member, gid, size, m, inside, c);
        if (!inside) return;
        float4 o = float4(out.read(gid));
        out.write(half4(float4(mix(o.rgb, v * m.gain, amount), o.a)), gid);
    }

    /// The moved mask at the frame's size.
    kernel void merge_moved(texture2d<float, access::sample> coarse [[texture(0)]],
                            texture2d<float, access::write> moved [[texture(1)]],
                            uint2 gid [[thread_position_in_grid]]) {
        uint2 size = uint2(moved.get_width(), moved.get_height());
        if (gid.x >= size.x || gid.y >= size.y) return;
        constexpr sampler smooth(coord::normalized, address::clamp_to_edge, filter::linear);
        moved.write(float4(coarse.sample(smooth, (float2(gid) + 0.5f) / float2(size)).r), gid);
    }
    """#
}

extension ShaderSource {
    /// Linear output limits shared with the interval proof in OutputGamutInteriorTests. Two lines let the lower
    /// bound follow the shadows down without excluding saturated midtones.
    static let outputGamutInterior = (ceiling: 0.85, shadows: (slope: 0.18, offset: 0.002), lights: (slope: 0.08, offset: 0.01))

    /// The output gamut mapping (`OutputGamut.map`, its CPU reference, step for step), in a library of its own
    /// (`GPU.outputGamutStage()`). It reads and writes float, so a picture in half or full floats maps alike.
    ///
    /// `output_gamut_map` retains the original mapping for saved recipes: the shaders compile with fast math, so the same
    /// sums written another way (a ray `r0 + s * dr`, a cusp from a table, a secant) round to other bits, and a picture's bytes are
    /// the mapping's contract. What makes the stage fast is only which pixels reach it (`output_gamut_unchanged`) and how they are
    /// dispatched (a list of them, `OutputGamutStage`): every pixel it might move is mapped by `output_gamut_map` itself.
    static let outputGamut = """
    #include <metal_stdlib>
    using namespace metal;

    // OutputGamut.Parameters, field for field.
    struct OutputGamutParameters {
        float3x3 lmsFromWorking;
        float3x3 workingFromLMS;
        float3x3 spaceFromLMS;
        float3x3 labFromRoots;
        float3x3 rootsFromLab;
        float threshold;
        float power;
        float alpha;
        float saturationReach;
        float workingReach;
        int marchSteps;
        int halvings;
        int blueTangent;
    };

    // Reciprocal C/L on the plane tangent to sRGB red = 0 at 264° (OutputGamut.blueLimit).
    static float output_gamut_blue_limit(float hueA, float hueB, constant OutputGamutParameters& p) {
        if (!p.blueTangent || hueB >= 0.0f || hueA < \(OutputGamut.blueStart)f) { return 0.0f; }
        float inverse = -(\(OutputGamut.blueNormal.x)f * hueA + \(OutputGamut.blueNormal.y)f * hueB);
        return inverse * p.saturationReach > 1.0f ? inverse : 0.0f;
    }

    static float3 output_gamut_cube(float3 v) { return v * v * v; }

    static bool output_gamut_inside(float3 v) {
        return min3(v.x, v.y, v.z) >= 0.0f && max3(v.x, v.y, v.z) <= 1.0f;
    }

    static float3 output_gamut_light(float s, float focal, float3 toward, float3x3 matrix,
                                     constant OutputGamutParameters& p) {
        return matrix * output_gamut_cube(p.rootsFromLab * float3(focal + s * toward.x, s * toward.y, s * toward.z));
    }

    // `rgb` as it comes into the output space; `changed` false where it is left exactly as it is.
    static float3 output_gamut_map(float3 rgb, constant OutputGamutParameters& p, thread bool& changed) {
        changed = false;
        float3 lms = p.lmsFromWorking * rgb;
        float3 roots = float3(copysign(powr(abs(lms.x), 1.0f / 3.0f), lms.x),
                              copysign(powr(abs(lms.y), 1.0f / 3.0f), lms.y),
                              copysign(powr(abs(lms.z), 1.0f / 3.0f), lms.z));
        float3 lab = p.labFromRoots * roots;
        float lightness = lab.x;
        float chroma = sqrt(lab.y * lab.y + lab.z * lab.z);
        if (!(chroma > 1e-5f) || !isfinite(lightness) || !isfinite(chroma)) { return rgb; }

        float hueA = lab.y / chroma, hueB = lab.z / chroma;
        float blue = output_gamut_blue_limit(hueA, hueB, p);
        float reach = 1.0f / p.threshold;
        float3 white = p.rootsFromLab[0];
        float3 rHi = reach * roots;
        float3 rLo = rHi - (reach - 1.0f) * white;
        float3 vLo = output_gamut_cube(rLo);
        float3 vHi = output_gamut_cube(rHi);
        float3 c0 = p.spaceFromLMS[0], c1 = p.spaceFromLMS[1], c2 = p.spaceFromLMS[2];
        float3 spaceLo = max(c0, 0.0f) * vLo.x + min(c0, 0.0f) * vHi.x
                       + max(c1, 0.0f) * vLo.y + min(c1, 0.0f) * vHi.y
                       + max(c2, 0.0f) * vLo.z + min(c2, 0.0f) * vHi.z;
        float3 spaceHi = max(c0, 0.0f) * vHi.x + min(c0, 0.0f) * vLo.x
                       + max(c1, 0.0f) * vHi.y + min(c1, 0.0f) * vLo.y
                       + max(c2, 0.0f) * vHi.z + min(c2, 0.0f) * vLo.z;
        if (blue == 0.0f && min3(spaceLo.x, spaceLo.y, spaceLo.z) >= 1e-5f && max3(spaceHi.x, spaceHi.y, spaceHi.z) <= 1.0f - 1e-5f) {
            return rgb;
        }
        int steps = p.marchSteps, halvings = p.halvings;

        // The hue's cusp.
        float3 step = p.rootsFromLab[1] * hueA + p.rootsFromLab[2] * hueB;
        float lo = 0.0f, hi = p.saturationReach;
        for (int i = 1; i <= steps; i++) {
            float s = p.saturationReach * float(i) / float(steps);
            float3 v = p.spaceFromLMS * output_gamut_cube(white + s * step);
            if (min3(v.x, v.y, v.z) < 0.0f) { hi = s; break; }
            lo = s;
        }
        for (int i = 0; i < halvings; i++) {
            float mid = (lo + hi) * 0.5f;
            float3 v = p.spaceFromLMS * output_gamut_cube(white + mid * step);
            if (min3(v.x, v.y, v.z) < 0.0f) { hi = mid; } else { lo = mid; }
        }
        if (blue > 0.0f) { lo = min(lo, 1.0f / blue); }
        float3 top = p.spaceFromLMS * output_gamut_cube(white + lo * step);
        float cuspL = powr(1.0f / max3(top.x, top.y, top.z), 1.0f / 3.0f);

        // The focal gray.
        float offset = lightness - cuspL;
        float side = offset > 0.0f ? 1.0f : (offset < 0.0f ? -1.0f : 0.0f);
        float k = max(2.0f * (offset > 0.0f ? 1.0f - cuspL : cuspL), 1e-4f);
        float e1 = 0.5f * k + abs(offset) + p.alpha * chroma / k;
        float focal = min(max(cuspL + 0.5f * side * (e1 - sqrt(max(e1 * e1 - 2.0f * k * abs(offset), 0.0f))), 1e-4f), 1.0f - 1e-4f);

        float3 toward = float3(lightness - focal, lab.y, lab.z);
        if (blue > 0.0f && reach * (chroma * blue - toward.x) > focal) {
            reach = focal / (chroma * blue - toward.x);
        } else if (output_gamut_inside(output_gamut_light(reach, focal, toward, p.spaceFromLMS, p))) { return rgb; }
        lo = 0.0f;
        hi = reach;
        for (int i = 1; i <= steps; i++) {
            float s = reach * float(i) / float(steps);
            if (!output_gamut_inside(output_gamut_light(s, focal, toward, p.spaceFromLMS, p))) { hi = s; break; }
            lo = s;
        }
        for (int i = 0; i < halvings; i++) {
            float mid = (lo + hi) * 0.5f;
            if (output_gamut_inside(output_gamut_light(mid, focal, toward, p.spaceFromLMS, p))) { lo = mid; } else { hi = mid; }
        }
        float exit = max(lo, 1e-6f);

        // Rec. 2020's boundary along the same line.
        float far = exit * p.workingReach;
        float outer = far;
        lo = exit;
        hi = far;
        for (int i = 1; i <= steps; i++) {
            float s = exit + (far - exit) * float(i) / float(steps);
            if (!output_gamut_inside(output_gamut_light(s, focal, toward, p.workingFromLMS, p))) { hi = s; outer = -1.0f; break; }
            lo = s;
        }
        if (outer < 0.0f) {
            for (int i = 0; i < halvings; i++) {
                float mid = (lo + hi) * 0.5f;
                if (output_gamut_inside(output_gamut_light(mid, focal, toward, p.workingFromLMS, p))) { lo = mid; } else { hi = mid; }
            }
            outer = lo;
        }
        float limit = max(outer / exit, 1.0f + 1e-3f);

        float distance = 1.0f / exit, threshold = p.threshold, power = p.power;
        float scale = (limit - threshold) / powr(powr((1.0f - threshold) / (limit - threshold), -power) - 1.0f, 1.0f / power);
        float x = (distance - threshold) / scale;
        float compressed = min(threshold + scale * x / powr(1.0f + powr(x, power), 1.0f / power), 1.0f);
        float f = compressed / distance;
        changed = true;
        return p.workingFromLMS * output_gamut_cube(p.rootsFromLab * float3(focal + f * toward.x, f * toward.y, f * toward.z));
    }

    // ---- Which pixels `output_gamut_map` leaves as they are, without its searches ----
    //
    // `output_gamut_map` leaves a colour as it is where the point `reach` of the way out along its line from the focal gray is
    // inside the space. First bound that point in linear light for every focal gray, before even taking cube roots.
    // For the remaining colours the cusp's lightness comes from a table over hue
    // (`OutputGamutCuspBin`, an interval holding the search's answer), the focal gray from it as an interval (`output_gamut_focal`),
    // and the point's box from that interval, with a margin of 1e-3 against the 1e-5 or so the searches' own rounding moves it:
    // a colour this finds inside is one the search finds inside too, so it is left as it is either way.

    // With threshold 0.95 the point at reach is spaceFromLMS * (cbrt(lms) - 0.05 * focal)^3 / 0.95^3.
    // The inverse matrix averages the space's channels, so each LMS value is in [lo, hi] too. The two lines below
    // leave room for the largest error of the secant of that cube-root expression on [lo, hi], even after the
    // matrix's negative weights. OutputGamutInteriorTests bounds the error over the whole region and all focal grays.
    static bool output_gamut_linear_inside(float3 space, float threshold) {
        float lo = min3(space.x, space.y, space.z), hi = max3(space.x, space.y, space.z);
        float shadows = \(outputGamutInterior.shadows.slope)f * hi + \(outputGamutInterior.shadows.offset)f;
        float lights = \(outputGamutInterior.lights.slope)f * hi + \(outputGamutInterior.lights.offset)f;
        return threshold == 0.95f && hi <= \(outputGamutInterior.ceiling)f && lo >= min(shadows, lights);
    }

    // One bin of the table over hue: the cusp's lightness at the bin's start and its rise across it, and how far the search's
    // answer can be from that line anywhere in the bin (measured, with margins; `OutputGamutStage.cuspTable`).
    struct OutputGamutCuspBin {
        float base;
        float rise;
        float reach;
        float unused;
    };

    // The box of the point `reach` of the way out from the focal gray, for every focal gray in [f0, f1], inside by `margin`. As
    // `output_gamut_map`'s first test, whose box is [0, 1]'s: the point's cube roots fall as the focal gray rises.
    static bool output_gamut_box_inside(float3 roots, float reach, float f0, float f1, float margin, constant OutputGamutParameters& p) {
        float3 white = p.rootsFromLab[0];
        float3 rHi = reach * roots - ((reach - 1.0f) * f0) * white;
        float3 rLo = reach * roots - ((reach - 1.0f) * f1) * white;
        float3 vLo = output_gamut_cube(rLo), vHi = output_gamut_cube(rHi);
        float3 c0 = p.spaceFromLMS[0], c1 = p.spaceFromLMS[1], c2 = p.spaceFromLMS[2];
        float3 spaceLo = max(c0, 0.0f) * vLo.x + min(c0, 0.0f) * vHi.x
                       + max(c1, 0.0f) * vLo.y + min(c1, 0.0f) * vHi.y
                       + max(c2, 0.0f) * vLo.z + min(c2, 0.0f) * vHi.z;
        float3 spaceHi = max(c0, 0.0f) * vHi.x + min(c0, 0.0f) * vLo.x
                       + max(c1, 0.0f) * vHi.y + min(c1, 0.0f) * vLo.y
                       + max(c2, 0.0f) * vHi.z + min(c2, 0.0f) * vLo.z;
        return min3(spaceLo.x, spaceLo.y, spaceLo.z) >= margin && max3(spaceHi.x, spaceHi.y, spaceHi.z) <= 1.0f - margin;
    }

    // An interval holding the focal gray `output_gamut_map` finds for every cusp lightness in [c0, c1], by interval arithmetic on
    // its formula. Its step from the cusp toward the colour's lightness, the lesser root t of t^2 - e1 t + k u / 2 = 0 (u the
    // distance between the two lightnesses), lies in [0, u], so where the colour's lightness is inside [c0, c1] the focal gray is too.
    static float2 output_gamut_focal(float lightness, float chroma, float c0, float c1, constant OutputGamutParameters& p) {
        float f0 = c0, f1 = c1;
        bool above = lightness - c1 > 0.0f, below = lightness - c0 < 0.0f;
        if (above || below) {
            float u0 = above ? lightness - c1 : c0 - lightness, u1 = above ? lightness - c0 : c1 - lightness;
            float k0 = above ? max(2.0f * (1.0f - c1), 1e-4f) : max(2.0f * c0, 1e-4f);
            float k1 = above ? max(2.0f * (1.0f - c0), 1e-4f) : max(2.0f * c1, 1e-4f);
            float e0 = 0.5f * k0 + u0 + p.alpha * chroma / k1, e1 = 0.5f * k1 + u1 + p.alpha * chroma / k0;
            float d0 = sqrt(max(e0 * e0 - 2.0f * k1 * u1, 0.0f)), d1 = sqrt(max(e1 * e1 - 2.0f * k0 * u0, 0.0f));
            float t0 = max(0.5f * (e0 - d1), 0.0f), t1 = min(0.5f * (e1 - d0), u1);
            f0 = above ? c0 + t0 : c0 - t1;
            f1 = above ? c1 + t1 : c1 - t0;
        }
        return float2(clamp(f0 - 1e-5f, 1e-4f, 1.0f - 1e-4f), clamp(f1 + 1e-5f, 1e-4f, 1.0f - 1e-4f));
    }

    // The interval the table says holds the cusp lightness `output_gamut_map`'s search finds for the hue of `lab`.
    static float2 output_gamut_cusp_interval(float3 lab, constant OutputGamutCuspBin* table, uint bins) {
        float position = (atan2(lab.z, lab.y) + M_PI_F) * (float(bins) / (2.0f * M_PI_F));
        float cell = floor(position);
        OutputGamutCuspBin bin = table[uint(int(cell)) % bins];
        float cusp = bin.base + bin.rise * clamp(position - cell, 0.0f, 1.0f);
        return float2(cusp - bin.reach, cusp + bin.reach);
    }

    // True only where `output_gamut_map` leaves `rgb` exactly as it is; false sends the pixel to `output_gamut_map`.
    static bool output_gamut_unchanged(float3 rgb, constant OutputGamutParameters& p, constant OutputGamutCuspBin* table, uint bins) {
        float3 lms = p.lmsFromWorking * rgb;
        float3 space = p.spaceFromLMS * lms;
        if (output_gamut_linear_inside(space, p.threshold)) { return true; }
        // An outside channel can go straight to the full mapper. It still makes
        // the final decision, including on values rounded across the boundary.
        if (min3(space.x, space.y, space.z) < 0.0f || max3(space.x, space.y, space.z) > 1.0f) { return false; }
        float3 roots = float3(copysign(powr(abs(lms.x), 1.0f / 3.0f), lms.x),
                              copysign(powr(abs(lms.y), 1.0f / 3.0f), lms.y),
                              copysign(powr(abs(lms.z), 1.0f / 3.0f), lms.z));
        float3 lab = p.labFromRoots * roots;
        float lightness = lab.x;
        float chroma = sqrt(lab.y * lab.y + lab.z * lab.z);
        if (!(chroma > 1e-5f) || !isfinite(lightness) || !isfinite(chroma)) { return true; }
        float reach = 1.0f / p.threshold;
        // At reach the tangent requires L - C * blue >= (1 - threshold) * focal.
        // Focal is at most one. Away from that plane the usual box test still applies.
        float blue = output_gamut_blue_limit(lab.y / chroma, lab.z / chroma, p);
        if (blue > 0.0f && lightness - chroma * blue < (1.0f - p.threshold) + 1e-4f) { return false; }
        float2 cusp = output_gamut_cusp_interval(lab, table, bins);
        float2 focal = output_gamut_focal(lightness, chroma, cusp.x, cusp.y, p);
        return output_gamut_box_inside(roots, reach, focal.x, focal.y, 1e-3f, p);
    }

    // The cusp's lightness `output_gamut_map`'s search finds for the hue at `index` of `count` steps around the circle from -pi,
    // for the table (`OutputGamutStage.cuspTable`): its lines, the hue's a and b its cosine and sine.
    kernel void output_gamut_cusp_samples(constant OutputGamutParameters& p [[buffer(0)]],
                                          device float* cusps [[buffer(1)]],
                                          constant uint& count [[buffer(2)]],
                                          uint index [[thread_position_in_grid]]) {
        if (index > count) { return; }
        float angle = -M_PI_F + 2.0f * M_PI_F * (float(index) / float(count));
        float hueA = cos(angle), hueB = sin(angle);
        float blue = output_gamut_blue_limit(hueA, hueB, p);
        int steps = p.marchSteps, halvings = p.halvings;
        float3 white = p.rootsFromLab[0];
        float3 step = p.rootsFromLab[1] * hueA + p.rootsFromLab[2] * hueB;
        float lo = 0.0f, hi = p.saturationReach;
        for (int i = 1; i <= steps; i++) {
            float s = p.saturationReach * float(i) / float(steps);
            float3 v = p.spaceFromLMS * output_gamut_cube(white + s * step);
            if (min3(v.x, v.y, v.z) < 0.0f) { hi = s; break; }
            lo = s;
        }
        for (int i = 0; i < halvings; i++) {
            float mid = (lo + hi) * 0.5f;
            float3 v = p.spaceFromLMS * output_gamut_cube(white + mid * step);
            if (min3(v.x, v.y, v.z) < 0.0f) { hi = mid; } else { lo = mid; }
        }
        if (blue > 0.0f) { lo = min(lo, 1.0f / blue); }
        float3 top = p.spaceFromLMS * output_gamut_cube(white + lo * step);
        cusps[index] = powr(1.0f / max3(top.x, top.y, top.z), 1.0f / 3.0f);
    }

    // ---- The stage's two passes ----
    //
    // Pass one maps dense groups and lists isolated pixels for pass two. The list
    // holds a count, pass two's threadgroup count, then one 32-bit word per pixel,
    // y over x. A pixel past the list's capacity is mapped in pass one.

    struct OutputGamutList {
        uint capacity;
        uint bins;
    };

    // Return true for a pixel to map now. With at least two thirds of Apple's 32
    // lanes active, mapping here saves the list for sparser groups. Skip both
    // reductions in the common case where the whole group is already inside.
    static bool output_gamut_list(bool slow, uint2 gid, device atomic_uint* count, device uint* listed, uint capacity) {
        if (!simd_any(slow)) { return false; }
        uint total = simd_sum(slow ? 1u : 0u);
        if (total >= 22u) { return slow; }
        uint below = simd_prefix_exclusive_sum(slow ? 1u : 0u);
        uint first = 0u;
        if (simd_is_first()) { first = atomic_fetch_add_explicit(count, total, memory_order_relaxed); }
        first = simd_broadcast_first(first);
        if (!slow) { return false; }
        uint slot = first + below;
        if (slot >= capacity) { return true; }
        listed[slot] = (gid.y << 16) | gid.x;
        return false;
    }

    kernel void output_gamut_copy_first(texture2d<float, access::read> input [[texture(0)]],
                                        texture2d<float, access::write> output [[texture(1)]],
                                        constant OutputGamutParameters& p [[buffer(0)]],
                                        constant OutputGamutCuspBin* table [[buffer(1)]],
                                        constant OutputGamutList& list [[buffer(2)]],
                                        device atomic_uint* count [[buffer(3)]],
                                        device uint* listed [[buffer(4)]],
                                        uint2 gid [[thread_position_in_grid]]) {
        bool inside = gid.x < output.get_width() && gid.y < output.get_height();
        float4 pixel = inside ? input.read(gid) : float4(0.0f);
        bool slow = inside && !output_gamut_unchanged(pixel.rgb, p, table, list.bins);
        if (inside && !slow) { output.write(pixel, gid); }
        if (output_gamut_list(slow, gid, count, listed, list.capacity)) {
            bool changed;
            float3 mapped = output_gamut_map(pixel.rgb, p, changed);
            output.write(changed ? float4(mapped, pixel.a) : pixel, gid);
        }
    }

    kernel void output_gamut_in_place_first(texture2d<float, access::read_write> image [[texture(0)]],
                                            constant OutputGamutParameters& p [[buffer(0)]],
                                            constant OutputGamutCuspBin* table [[buffer(1)]],
                                            constant OutputGamutList& list [[buffer(2)]],
                                            device atomic_uint* count [[buffer(3)]],
                                            device uint* listed [[buffer(4)]],
                                            uint2 gid [[thread_position_in_grid]]) {
        bool inside = gid.x < image.get_width() && gid.y < image.get_height();
        float4 pixel = inside ? image.read(gid) : float4(0.0f);
        bool slow = inside && !output_gamut_unchanged(pixel.rgb, p, table, list.bins);
        if (output_gamut_list(slow, gid, count, listed, list.capacity)) {
            bool changed;
            float3 mapped = output_gamut_map(pixel.rgb, p, changed);
            if (changed) { image.write(float4(mapped, pixel.a), gid); }
        }
    }

    // Pass two's threadgroups of 64, for an indirect dispatch.
    kernel void output_gamut_list_groups(device uint* count [[buffer(3)]],
                                         constant OutputGamutList& list [[buffer(2)]]) {
        uint listed = min(count[0], list.capacity);
        count[1] = (listed + 63u) / 64u;
        count[2] = 1u;
        count[3] = 1u;
    }

    kernel void output_gamut_copy_listed(texture2d<float, access::read> input [[texture(0)]],
                                         texture2d<float, access::write> output [[texture(1)]],
                                         constant OutputGamutParameters& p [[buffer(0)]],
                                         constant OutputGamutList& list [[buffer(2)]],
                                         device const uint* count [[buffer(3)]],
                                         device const uint* listed [[buffer(4)]],
                                         uint index [[thread_position_in_grid]]) {
        if (index >= min(count[0], list.capacity)) { return; }
        uint2 gid = uint2(listed[index] & 0xffffu, listed[index] >> 16);
        float4 pixel = input.read(gid);
        bool changed;
        float3 mapped = output_gamut_map(pixel.rgb, p, changed);
        output.write(changed ? float4(mapped, pixel.a) : pixel, gid);
    }

    kernel void output_gamut_in_place_listed(texture2d<float, access::read_write> image [[texture(0)]],
                                             constant OutputGamutParameters& p [[buffer(0)]],
                                             constant OutputGamutList& list [[buffer(2)]],
                                             device const uint* count [[buffer(3)]],
                                             device const uint* listed [[buffer(4)]],
                                             uint index [[thread_position_in_grid]]) {
        if (index >= min(count[0], list.capacity)) { return; }
        uint2 gid = uint2(listed[index] & 0xffffu, listed[index] >> 16);
        float4 pixel = image.read(gid);
        bool changed;
        float3 mapped = output_gamut_map(pixel.rgb, p, changed);
        if (changed) { image.write(float4(mapped, pixel.a), gid); }
    }
    """
}

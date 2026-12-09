extension ShaderSource {
    /// Core Oklab gamut-mapping structs and functions shared by `OutputGamutStage` and `DisplayConvertStage`.
    static let outputGamutCore = """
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
    };

    // Precomputed acceleration data for OutputGamutStage (kept in buffer(1) so OutputGamutParameters layout is unchanged).
    struct OutputGamutExtra {
        float3x3 spaceFromWorking;
        float3x3 absSpaceFromLMS;
        float3 tanSlope;
        float3 tanIntercept;
        float reach;
        float reach3;
        float cuspInvStep;
        uint cuspMask;
    };

    static inline float3 output_gamut_cube(float3 v) { return v * v * v; }

    // A float as a write into a half texture stores it: rounded toward zero (measured on every kind of float, NaN and infinity among
    // them), where a cast to half rounds to nearest.
    static inline half output_gamut_rtz_half(float x) {
        half h = half(x);
        if (abs(float(h)) > abs(x)) { h = as_type<half>(ushort(as_type<ushort>(h) - ushort(1))); }
        return h;
    }

    static inline bool output_gamut_inside(float3 v) {
        return min3(v.x, v.y, v.z) >= 0.0f && max3(v.x, v.y, v.z) <= 1.0f;
    }

    static inline float3 output_gamut_ray(float3 r0, float3 dr, float s, float3x3 m) {
        float3 r = fma(s, dr, r0);
        return m * (r * r * r);
    }

    // `rgb` as it comes into the output space; `changed` false where it is left exactly as it is.
    static inline float3 output_gamut_map(float3 rgb, constant OutputGamutParameters& p,
                                          constant OutputGamutExtra& ex,
                                          constant float2* cuspTable, thread bool& changed) {
        changed = false;

        // Fast linear-RGB safe-box early-out: 1 mat3x3 (9 FMAs), zero powr/sqrt.
        // Exhaustively verified safe boxes in linear output RGB where output_gamut_map never modifies rgb.
        float3 spaceRGB = ex.spaceFromWorking * rgb;
        if ((all(spaceRGB >= 0.075f) && all(spaceRGB <= 0.925f)) ||
            (all(spaceRGB >= 0.045f) && all(spaceRGB <= 0.90f))) {
            return rgb;
        }

        float3 lms = p.lmsFromWorking * rgb;

        // Provably conservative linear-LMS early-out before powr(..., 1/3) for near-black / near-neutral pixels.
        if (all(lms >= 0.0f) && all(lms <= 1.0f)) {
            float3 vHi = ex.reach3 * lms;
            float3 vLo = max(fma(ex.tanSlope.x, lms, ex.tanIntercept.x),
                             max(fma(ex.tanSlope.y, lms, ex.tanIntercept.y),
                                 fma(ex.tanSlope.z, lms, ex.tanIntercept.z)));
            float3 vMid = 0.5f * (vHi + vLo);
            float3 vRad = 0.5f * (vHi - vLo);
            float3 spaceMid = p.spaceFromLMS * vMid;
            float3 spaceRad = ex.absSpaceFromLMS * vRad;
            if (all(spaceMid - spaceRad >= 1e-4f) && all(spaceMid + spaceRad <= 1.0f - 1e-4f)) {
                return rgb;
            }
        }

        float3 roots = float3(copysign(powr(abs(lms.x), 1.0f / 3.0f), lms.x),
                              copysign(powr(abs(lms.y), 1.0f / 3.0f), lms.y),
                              copysign(powr(abs(lms.z), 1.0f / 3.0f), lms.z));
        float3 lab = p.labFromRoots * roots;
        float lightness = lab.x;
        float chroma = sqrt(lab.y * lab.y + lab.z * lab.z);
        if (!(chroma > 1e-5f) || !isfinite(lightness) || !isfinite(chroma)) { return rgb; }

        float reach = ex.reach;
        float3 white = p.rootsFromLab[0];
        float3 rHi = reach * roots;
        float3 rLo = rHi - (reach - 1.0f) * white;
        float3 vLo = output_gamut_cube(rLo);
        float3 vHi = output_gamut_cube(rHi);
        float3 vMid = 0.5f * (vHi + vLo);
        float3 vRad = 0.5f * (vHi - vLo);
        float3 spaceMid = p.spaceFromLMS * vMid;
        float3 spaceRad = ex.absSpaceFromLMS * vRad;
        if (all(spaceMid - spaceRad >= 1e-5f) && all(spaceMid + spaceRad <= 1.0f - 1e-5f)) {
            return rgb;
        }
        int steps = p.marchSteps, halvings = p.halvings;

        // The hue's cusp via precomputed 1D LUT: direct linear interpolation on smooth bins (~98% of hues),
        // Newton/exact fallback only in the narrow bins around the 3 RGB primary cusps.
        float angle = atan2(lab.z, lab.y) + M_PI_F;
        float pos = angle * ex.cuspInvStep;
        float fpos = floor(pos);
        uint idx = uint(int(fpos)) & ex.cuspMask;
        uint idxNext = (idx + 1u) & ex.cuspMask;
        float frac = pos - fpos;
        float2 entry0 = cuspTable[idx];
        float cuspL;
        if (entry0.y < 0.0f) {
            cuspL = mix(entry0.x, cuspTable[idxNext].x, frac);
        } else {
            float hueA = lab.y / chroma, hueB = lab.z / chroma;
            float3 step = p.rootsFromLab[1] * hueA + p.rootsFromLab[2] * hueB;
            float sLut = entry0.y;
            float sCusp = sLut;
            bool cuspConverged = false;
            for (int iter = 0; iter < 5; iter++) {
                float3 r = fma(sCusp, step, white);
                float3 r2 = r * r;
                float3 v = p.spaceFromLMS * (r2 * r);
                float3 dv = p.spaceFromLMS * (3.0f * r2 * step);
                float mn = v.x, dmn = dv.x;
                if (v.y < mn) { mn = v.y; dmn = dv.y; }
                if (v.z < mn) { mn = v.z; dmn = dv.z; }
                if (abs(dmn) <= 1e-12f) { break; }
                float delta = mn / dmn;
                sCusp = clamp(sCusp - delta, 0.0f, p.saturationReach);
                if (abs(delta) < 1e-6f) {
                    cuspConverged = (abs(sCusp - sLut) < 0.03f);
                    break;
                }
            }
            if (!cuspConverged) {
                float clo = 0.0f, chi = p.saturationReach;
                float invStepsC = 1.0f / float(steps);
                for (int i = 1; i <= steps; i++) {
                    float s = p.saturationReach * float(i) * invStepsC;
                    float3 v = output_gamut_ray(white, step, s, p.spaceFromLMS);
                    if (min3(v.x, v.y, v.z) < 0.0f) { chi = s; break; }
                    clo = s;
                }
                for (int i = 0; i < halvings; i++) {
                    float mid = (clo + chi) * 0.5f;
                    float3 v = output_gamut_ray(white, step, mid, p.spaceFromLMS);
                    if (min3(v.x, v.y, v.z) < 0.0f) { chi = mid; } else { clo = mid; }
                }
                sCusp = clo;
            }
            float3 top = output_gamut_ray(white, step, sCusp, p.spaceFromLMS);
            cuspL = powr(1.0f / max3(top.x, top.y, top.z), 1.0f / 3.0f);
        }

        // The focal gray.
        float offset = lightness - cuspL;
        float side = offset > 0.0f ? 1.0f : (offset < 0.0f ? -1.0f : 0.0f);
        float k = max(2.0f * (offset > 0.0f ? 1.0f - cuspL : cuspL), 1e-4f);
        float e1 = 0.5f * k + abs(offset) + p.alpha * chroma / k;
        float focal = min(max(cuspL + 0.5f * side * (e1 - sqrt(max(e1 * e1 - 2.0f * k * abs(offset), 0.0f))), 1e-4f), 1.0f - 1e-4f);

        // Ray r(s) = r0 + s * dr in cube-root LMS space.
        float3 toward = float3(lightness - focal, lab.y, lab.z);
        float3 r0 = focal * white;
        float3 dr = p.rootsFromLab * toward;
        if (output_gamut_inside(output_gamut_ray(r0, dr, reach, p.spaceFromLMS))) { return rgb; }

        // The march to the first point outside, then halvings, as the CPU reference (step for step: the march's steps are exact in
        // float either way, and a secant here found another crossing than the reference's on some lines, up to 7e-5 away in float).
        float lo = 0.0f, hi = reach;
        float invSteps = 1.0f / float(steps);
        for (int i = 1; i < steps; i++) {
            float s = reach * float(i) * invSteps;
            if (!output_gamut_inside(output_gamut_ray(r0, dr, s, p.spaceFromLMS))) { hi = s; break; }
            lo = s;
        }
        for (int i = 0; i < halvings; i++) {
            float mid = (lo + hi) * 0.5f;
            if (output_gamut_inside(output_gamut_ray(r0, dr, mid, p.spaceFromLMS))) { lo = mid; } else { hi = mid; }
        }
        float exit = max(lo, 1e-6f);

        // Rec. 2020's boundary along the same line.
        float far = exit * p.workingReach;
        float outer = far;
        lo = exit;
        hi = far;
        float span = far - exit;
        for (int i = 1; i <= steps; i++) {
            float s = exit + span * float(i) * invSteps;
            if (!output_gamut_inside(output_gamut_ray(r0, dr, s, p.workingFromLMS))) { hi = s; outer = -1.0f; break; }
            lo = s;
        }
        if (outer < 0.0f) {
            for (int i = 0; i < halvings; i++) {
                float mid = (lo + hi) * 0.5f;
                if (output_gamut_inside(output_gamut_ray(r0, dr, mid, p.workingFromLMS))) { lo = mid; } else { hi = mid; }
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
        return output_gamut_ray(r0, dr, f, p.workingFromLMS);
    }
    """

    /// The output gamut mapping (`OutputGamut.map`, its CPU reference, step for step), in a library of its own
    /// (`GPU.outputGamutStage()`). It reads and writes float, so a picture in half or full floats maps alike.
    static let outputGamut = """
    #include <metal_stdlib>
    using namespace metal;

    \(outputGamutCore)

    // A half texture's own conversion rounds the mapped light toward zero as it is written (`output_gamut_rtz_half` is that rounding).
    kernel void output_gamut_in_place(texture2d<float, access::read_write> image [[texture(0)]],
                                      constant OutputGamutParameters& p [[buffer(0)]],
                                      constant OutputGamutExtra& ex [[buffer(1)]],
                                      constant float2* cuspTable [[buffer(2)]],
                                      uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= image.get_width() || gid.y >= image.get_height()) { return; }
        float4 pixel = image.read(gid);
        bool changed;
        float3 mapped = output_gamut_map(pixel.rgb, p, ex, cuspTable, changed);
        if (changed) { image.write(float4(mapped, pixel.a), gid); }
    }

    kernel void output_gamut_copy(texture2d<float, access::read> input [[texture(0)]],
                                  texture2d<float, access::write> output [[texture(1)]],
                                  constant OutputGamutParameters& p [[buffer(0)]],
                                  constant OutputGamutExtra& ex [[buffer(1)]],
                                  constant float2* cuspTable [[buffer(2)]],
                                  uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= output.get_width() || gid.y >= output.get_height()) { return; }
        float4 pixel = input.read(gid);
        bool changed;
        float3 mapped = output_gamut_map(pixel.rgb, p, ex, cuspTable, changed);
        output.write(changed ? float4(mapped, pixel.a) : pixel, gid);
    }
    """
}

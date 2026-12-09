extension ShaderSource {
    /// The output gamut mapping (`OutputGamut.map`, its CPU reference, step for step), in a library of its own
    /// (`GPU.outputGamutStage()`). It reads and writes float, so a picture in half or full floats maps alike.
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
    };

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
        if (min3(spaceLo.x, spaceLo.y, spaceLo.z) >= 1e-5f && max3(spaceHi.x, spaceHi.y, spaceHi.z) <= 1.0f - 1e-5f) {
            return rgb;
        }
        int steps = p.marchSteps, halvings = p.halvings;

        // The hue's cusp.
        float hueA = lab.y / chroma, hueB = lab.z / chroma;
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
        float3 top = p.spaceFromLMS * output_gamut_cube(white + lo * step);
        float cuspL = powr(1.0f / max3(top.x, top.y, top.z), 1.0f / 3.0f);

        // The focal gray.
        float offset = lightness - cuspL;
        float side = offset > 0.0f ? 1.0f : (offset < 0.0f ? -1.0f : 0.0f);
        float k = max(2.0f * (offset > 0.0f ? 1.0f - cuspL : cuspL), 1e-4f);
        float e1 = 0.5f * k + abs(offset) + p.alpha * chroma / k;
        float focal = min(max(cuspL + 0.5f * side * (e1 - sqrt(max(e1 * e1 - 2.0f * k * abs(offset), 0.0f))), 1e-4f), 1.0f - 1e-4f);

        float3 toward = float3(lightness - focal, lab.y, lab.z);
        if (output_gamut_inside(output_gamut_light(reach, focal, toward, p.spaceFromLMS, p))) { return rgb; }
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

    kernel void output_gamut_in_place(texture2d<float, access::read_write> image [[texture(0)]],
                                      constant OutputGamutParameters& p [[buffer(0)]],
                                      uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= image.get_width() || gid.y >= image.get_height()) { return; }
        float4 pixel = image.read(gid);
        bool changed;
        float3 mapped = output_gamut_map(pixel.rgb, p, changed);
        if (changed) { image.write(float4(mapped, pixel.a), gid); }
    }

    kernel void output_gamut_copy(texture2d<float, access::read> input [[texture(0)]],
                                  texture2d<float, access::write> output [[texture(1)]],
                                  constant OutputGamutParameters& p [[buffer(0)]],
                                  uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= output.get_width() || gid.y >= output.get_height()) { return; }
        float4 pixel = input.read(gid);
        bool changed;
        float3 mapped = output_gamut_map(pixel.rgb, p, changed);
        output.write(changed ? float4(mapped, pixel.a) : pixel, gid);
    }
    """
}

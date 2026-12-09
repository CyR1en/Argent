/// Metal shader source, compiled at runtime.
///
/// Runtime compilation keeps the package buildable with Command Line Tools alone
/// (the offline `metal` compiler ships only with Xcode) and costs about 100 ms once
/// per process. The app target can move this to a precompiled metallib later.
enum ShaderSource {
    /// Any compiler's scene mapping of a frame pixel's own light, as `lut3D` compiles it: one text, so the two-input form Presence's
    /// Dehaze needs (`manualSceneOf`) is made from it and not kept beside it.
    static let manualSceneAt = """
        static inline float3 manual_scene_at(float3 rgb, float2 uv, texture2d<float, access::sample> base,
                                             device const float *tables, constant ManualCurveParameters &p) {
            if (p.sceneTables == 0) { return manual_scene(rgb, p); }
            if (p.sceneActive == 0) { return rgb; }
            float3 exposed = rgb * p.exposureGain;
            if (p.localActive == 0 && p.globalActive == 0) { return exposed; }
            float guide = manual_guide(rgb);
            float local = p.localActive != 0
                ? manual_table(tables + p.tableCount, tone_base_log2(guide, uv, base) + p.baseOffset, p) : 0.0f;
            float global = p.globalActive != 0 ? manual_table(tables, guide + p.guideOffset + local, p) : 0.0f;
            return exposed * exp2(local + global);
        }
        """

    static let lut3D = """
    #include <metal_stdlib>
    using namespace metal;

    struct LayerExposureParameters {
        float3x3 matrix;
        float3 cameraGray, targetGain;
        float epsilon, storageScale;
        uint mode;
        float4 transport;
    };

    struct LUTParams {
        float logMin;
        float logMax;
        float midGray;
        uint  lutSize;
        float exposureStops;
        float silverR;
        float silverG;
        float silverB;
        float4 domainMin;
        float4 domainMax;
        LayerExposureParameters layer;
    };

    struct PrintParams {
        float offsetR;
        float offsetG;
        float offsetB;
        uint  lutSize;
        // Grain: the per-pixel scale on the stock's sigma48 (0 for none), the two noise
        // tiles' offsets, and the number of entries in the sigma table.
        float grainScale;
        uint  grainAX;
        uint  grainAY;
        uint  grainBX;
        uint  grainBY;
        uint  sigmaCount;
        // Capture sharpening (apply_print_lut_sharpened only): the sensor mask's share of the
        // detail and its kernel's taps either side, the soft threshold, the luminance weights,
        // then the same two for the mask that takes out the decoder's scaling.
        float sharpenAmount;
        float sharpenThreshold;
        uint  sharpenRadius;
        float lumaR;
        float lumaG;
        float lumaB;
        float scalingAmount;
        uint  scalingRadius;
        float silverContrast;
        uint monochromeGrain;
        float4 domainMin;
        float4 domainMax;
    };

    // ManualRenderSettings 2026-10-09-1, 2026-10-29-1 and 2026-11-06-1. The block mirrors
    // ManualCurveParameters in Swift; scene and print mappings are fused into existing passes, with a
    // literal identity bypass. Constants belong to the compiler version, not to a preview's
    // resolution. The last eight fields are the gain-table compilers': the tables' geometry, which of
    // them are set, and the offsets from the guide's units to stops from the reference. guideOffset is
    // after Exposure and reads the global table. baseOffset reads the local table: before Exposure on
    // 2026-11-06-1, and on 2026-10-29-1 after it, equal to guideOffset.
    struct ManualCurveParameters {
        float exposureGain;
        float sceneReference;
        float highlights;
        float shadows;
        float contrastSlope;
        float whiteEndpoint;
        float blackEndpoint;
        uint sceneActive;
        uint printActive;
        uint sceneTables;
        uint localActive;
        uint globalActive;
        uint tableCount;
        float tableStart;
        float tableScale;
        float guideOffset;
        float baseOffset;
    };

    struct ToneCurveParameters {
        float4 startSlope;
        float4 endSlope;
        uint activeMask;
        uint tableSize;
        uint finiteOutput;
    };

    static inline float curve_encode(float value) {
        return value <= 0.0031308f ? 12.92f * value : 1.055f * pow(value, 1.0f / 2.4f) - 0.055f;
    }
    static inline float curve_decode(float value) {
        return value <= 0.04045f ? value / 12.92f : pow((value + 0.055f) / 1.055f, 2.4f);
    }
    static inline float curve_sample(float input, uint channel, texture2d<float, access::read> table,
                                     constant ToneCurveParameters &p) {
        if ((p.activeMask & (1u << channel)) == 0) { return input; }
        if (input <= 0.0f) { return table.read(uint2(0, 0))[channel] + input * p.startSlope[channel]; }
        if (input >= 1.0f) {
            return table.read(uint2(p.tableSize - 1, 0))[channel] + (input - 1.0f) * p.endSlope[channel];
        }
        float position = input * float(p.tableSize - 1);
        uint low = uint(position);
        float a = table.read(uint2(low, 0))[channel], b = table.read(uint2(low + 1, 0))[channel];
        return a + (b - a) * (position - float(low));
    }
    static inline float3 tone_curves(float3 rgb, texture2d<float, access::read> table,
                                     constant ToneCurveParameters &p) {
        if (p.activeMask == 0) { return rgb; }
        float3 result = rgb;
        if ((p.activeMask & 1u) != 0) {
            float luminance = dot(rgb, float3(0.2627f, 0.6780f, 0.0593f));
            float mapped = curve_decode(curve_sample(curve_encode(luminance), 0, table, p));
            float t = mapped >= 0.0f ? clamp(luminance / 0.02f, 0.0f, 1.0f) : 0.0f;
            float blend = t * t * (3.0f - 2.0f * t);
            float gain = luminance > 0.0f && mapped >= 0.0f ? mapped / max(luminance, 1e-6f) : 1.0f;
            result = rgb * (1.0f + (gain - 1.0f) * blend) + (mapped - luminance) * (1.0f - blend);
        }
        for (uint i = 0; i < 3; i++) {
            if ((p.activeMask & (1u << (i + 1))) != 0) {
                result[i] = curve_decode(curve_sample(curve_encode(result[i]), i + 1, table, p));
            }
        }
        return result;
    }

    static inline half3 print_storage(float3 rgb, constant ToneCurveParameters &p) {
        // Legal steep Tone and RGB curves can produce finite float values beyond half's
        // range. Preserve their composition, then keep the output texture finite. The
        // version-selected flag leaves recorded version-1 pixels unchanged.
        if (p.finiteOutput != 0) { rgb = clamp(rgb, float3(-65504.0f), float3(65504.0f)); }
        return half3(rgb);
    }

    static inline half3 silver_storage(half3 rgb, constant PrintParams &p) {
        if (p.silverContrast == 0.0f || (rgb.r == rgb.g && rgb.g == rgb.b)) { return rgb; }
        return half3(half(dot(float3(rgb), float3(0.2627f, 0.6780f, 0.0593f))));
    }

    static inline float manual_luminance(float3 rgb) {
        return dot(rgb, float3(0.2627f, 0.6780f, 0.0593f));
    }

    static inline float manual_logistic(float x) { return 1.0f / (1.0f + exp(-x)); }

    static inline float3 manual_scene(float3 rgb, constant ManualCurveParameters &p) {
        if (p.sceneActive == 0) { return rgb; }
        float3 exposed = rgb * p.exposureGain;
        if (p.highlights == 0.0f && p.shadows == 0.0f) { return exposed; }
        float luminance = manual_luminance(exposed);
        float guarded = sqrt(luminance * luminance + 1e-12f);
        float stops = log2(guarded / p.sceneReference);
        float shift = p.highlights * manual_logistic((stops - 1.0f) * 0.5f)
                    + p.shadows * manual_logistic(-(stops + 1.0f) * 0.5f);
        return exposed * exp2(shift);
    }

    // The gain-table compilers (ManualToneTables). A gain table in stops: linear between samples,
    // constant beyond the ends, the same arithmetic as ManualToneTables.value(_:at:) on the CPU.
    static inline float manual_table(device const float *table, float x, constant ManualCurveParameters &p) {
        float position = clamp((x - p.tableStart) * p.tableScale, 0.0f, float(p.tableCount - 1));
        uint low = min(uint(position), p.tableCount - 2);
        float a = table[low], b = table[low + 1];
        return a + (b - a) * (position - float(low));
    }

    // log2 of the Rec. 2020 luminance before Exposure, guarded neutrally at zero and below: what
    // the local base field filters (tone_base_log2) and what each pixel is measured by.
    static inline float manual_guide(float3 rgb) { return tone_base_field_guide(rgb); }

    // Any compiler's scene mapping for a frame pixel at `uv`. 2026-10-09-1 is manual_scene as it
    // was. The gain-table compilers: Exposure's gain, then one gain for all three channels, the local
    // table at the pixel's base plus the global table at its own light moved by that, from `tables`
    // (global samples, then local). Unset tables are not read, and neither is the base field without
    // the local one. Every render without Presence's scene stages takes this text as it was.
    \(manualSceneAt)

    // The same mapping of `light` with its local base read at the untouched pixel `rgb`: made from the
    // text above by exact edits (PresenceShaders.swift), for Presence's Dehaze (scene_at).
    \(manualSceneOf)

    // Rational contrast about print mid-gray. Both pieces meet with derivative k; the
    // endpoint slopes are 1/k and continue linearly through signed or over-white values.
    static inline float manual_contrast(float luminance, float k) {
        if (k == 1.0f) { return luminance; }
        if (luminance <= 0.0f) { return luminance / k; }
        if (luminance >= 1.0f) { return 1.0f + (luminance - 1.0f) / k; }
        if (luminance <= 0.18f) {
            float t = luminance / 0.18f;
            return 0.18f * t / (k + (1.0f - k) * t);
        }
        float t = (1.0f - luminance) / 0.82f;
        return 1.0f - 0.82f * t / (k + (1.0f - k) * t);
    }

    static inline float3 manual_print(float3 rgb, constant ManualCurveParameters &p) {
        if (p.printActive == 0) { return rgb; }
        float luminance = manual_luminance(rgb);
        float curve = manual_contrast(luminance, p.contrastSlope);
        float span = p.whiteEndpoint - p.blackEndpoint;
        float mapped = p.blackEndpoint + span * curve;
        float contrastGain = p.contrastSlope == 1.0f ? 1.0f : luminance <= 0.0f ? 1.0f / p.contrastSlope
            : luminance <= 0.18f ? 1.0f / (p.contrastSlope + (1.0f - p.contrastSlope) * luminance / 0.18f)
            : curve / luminance;
        // Preserve chromaticity away from black; lift the toe neutrally rather than
        // multiplying chroma noise by an unbounded gain or reversing a signed channel.
        float blend = luminance > 0.0f
            ? smoothstep(0.0f, 0.02f, p.blackEndpoint < 0.0f ? max(mapped, 0.0f) : luminance) : 0.0f;
        float endpointGain = luminance > 0.0f ? p.blackEndpoint * blend / luminance : 0.0f;
        return rgb * (span * contrastGain + endpointGain) + p.blackEndpoint * (1.0f - blend);
    }

    \(presenceParameters)
    \(presenceScene)
    \(presencePrint)
    // What every Negative kernel and the halation source map a pixel's light by: Presence's Dehaze on
    // the light before Exposure, the Light mapping of what it leaves with the untouched base, and
    // Clarity's and Texture's stops added to the Light gains (PresenceScene). With no scene slider set
    // it is manual_scene_at: a branch, so a render without them keeps its bytes.
    static inline float3 scene_at(float3 rgb, float2 uv, texture2d<float, access::sample> base,
                                  device const float *tables, constant ManualCurveParameters &p,
                                  constant PresenceSceneParameters &q, device const float *weights,
                                  texture2d<float, access::sample> clarity, texture2d<float, access::sample> texture,
                                  texture2d<float, access::sample> dehaze) {
        if (q.active == 0u) { return manual_scene_at(rgb, uv, base, tables, p); }
        float guide = manual_guide(rgb);
        return manual_scene_of(presence_dehaze(rgb, guide, uv, q, dehaze), rgb, uv, base, tables, p)
            * exp2(presence_detail_stops(guide, uv, q, weights, clarity, texture));
    }

    static inline float3 compress_scene_gamut(float3 rgb) {
        float ach = max(rgb.r, max(rgb.g, rgb.b));
        if (ach <= 0.0f) { return rgb; }
        const float threshold = \(GamutCompression.threshold)f;
        const float power = \(GamutCompression.power)f;
        const float3 limits = float3(\(GamutCompression.limits.x)f, \(GamutCompression.limits.y)f, \(GamutCompression.limits.z)f);
        float3 distance = (ach - rgb) / abs(ach);
        float3 width = limits - threshold;
        float3 scale = width / pow(pow((1.0f - threshold) / width, float3(-power)) - 1.0f, float3(1.0f / power));
        float3 nd = max(distance - threshold, float3(0.0f)) / scale;
        float3 cd = threshold + scale * nd / pow(1.0f + pow(nd, float3(power)), float3(1.0f / power));
        return select(rgb, ach - cd * abs(ach), distance > threshold);
    }

    static inline float3 layer_exposure(float3 scene, constant LUTParams &p) {
        float3 v = compress_scene_gamut(scene);
        float3 e = p.layer.targetGain * (p.layer.matrix * (v / p.layer.cameraGray));
        const float3 y(0.2627f, 0.6780f, 0.0593f);
        float3 b = p.layer.targetGain * (max(dot(v,y), 0.f) / max(dot(p.layer.cameraGray,y), 1e-12f));
        float3 f = abs(p.layer.epsilon*b), hi = max(abs(e),f);
        float3 q = min(abs(e),f)/max(hi,1e-38f);
        return max(e + hi*sqrt(1.f+q*q), 0.f)
            * (exp2(p.exposureStops) / (1.f + sqrt(1.f+p.layer.epsilon*p.layer.epsilon)));
    }

    static inline float3 layer_address(float3 e, constant LUTParams &p) {
        float3 scale = 0.18f * exp2(p.domainMax.xyz) / max(e, 1e-12f);
        e *= min(1.f, min(scale.r, min(scale.g, scale.b)));
        return log2(max(e, 0.18f * exp2(p.domainMin.xyz)) / 0.18f);
    }

    static inline float3 layer_excess(float3 e, float threshold) {
        float knee = threshold * (exp2(0.25f)-exp2(-0.25f));
        float3 d = e-threshold;
        float3 t = clamp(d+knee,0.f,2.f*knee);
        return max(d-knee,0.f) + t*t/(4.f*knee);
    }
    // Exact half-pixel coordinates for bilinear synthesis. Integer remainders avoid loss of
    // fractional precision on wide frames and give the restriction precisely the same taps.
    static inline float2 layer_position(int i, int fine, int coarse) {
        int n = (2*i + 1)*coarse - fine, d = 2*fine;
        int lo = n < 0 ? -1 : n/d;
        return float2(float(lo), float(n-lo*d)/float(d));
    }
    static inline float axis_weight(int i, int c, int nf, int nc) {
        float2 p = layer_position(i,nf,nc);
        int j = int(p.x);
        return (clamp(j,0,nc-1)==c ? 1.f-p.y : 0.f) + (clamp(j+1,0,nc-1)==c ? p.y : 0.f);
    }
    template <access A>
    static inline float2 layer_up(texture2d<float, A> coarse, uint2 id, int2 fine) {
        int2 n(coarse.get_width(), coarse.get_height());
        float2 x = layer_position(id.x,fine.x,n.x), y = layer_position(id.y,fine.y,n.y);
        int2 lo(int(x.x),int(y.x)), hi = lo+1;
        lo = clamp(lo,0,n-1); hi = clamp(hi,0,n-1);
        return mix(mix(coarse.read(uint2(lo)).rg,coarse.read(uint2(hi.x,lo.y)).rg,x.y),
                   mix(coarse.read(uint2(lo.x,hi.y)).rg,coarse.read(uint2(hi)).rg,x.y), y.y);
    }
    static inline float3 layer_return_address(float3 scene, float2 received, constant LUTParams &p) {
        float3 e=layer_exposure(scene,p);
        e+=p.layer.transport.xyz*(float3(received,0)-layer_excess(e,p.layer.transport.w));
        if(p.silverR>0.f) { return float3(saturate((log2(max(e.x,1e-6f)/p.midGray)-p.logMin)/(p.logMax-p.logMin))); }
        return layer_address(e,p);
    }

    // Scene-linear to the LUT's log input domain: 0 = logMin stops below mid-gray,
    // 1 = logMax stops above. Matches LogEncoding in LUT3D.swift. exposureStops
    // shifts the negative's exposure before encoding, which is how Rated at arrives.
    static inline float3 encode_log(float3 linear, constant LUTParams &p) {
        if (p.layer.mode != 0u) {
            float3 e = layer_exposure(linear, p);
            return p.layer.mode == 2u ? e * p.layer.storageScale : layer_address(e, p);
        }
        float floor = min(1e-6f, p.midGray * exp2(p.logMin));
        if (p.silverR > 0.0f) {
            float gray = max(dot(compress_scene_gamut(linear), float3(p.silverR, p.silverG, p.silverB)), floor);
            float stops = log2(gray / p.midGray) + p.exposureStops;
            return float3(saturate((stops - p.logMin) / (p.logMax - p.logMin)));
        }
        float3 v = max(compress_scene_gamut(linear), float3(floor));
        float3 stops = log2(v / p.midGray) + p.exposureStops;
        return saturate((stops - p.logMin) / (p.logMax - p.logMin));
    }

    static inline float3 fetch(texture3d<half, access::read> lut, uint x, uint y, uint z) {
        return float3(lut.read(uint3(x, y, z)).rgb);
    }

    static inline float3 unit_lut_domain(float3 input, float3 lower, float3 upper) {
        return (clamp(input, lower, upper) - lower) / (upper - lower);
    }

    // Tetrahedral interpolation: four fetches per pixel and no hue skew on the
    // gray axis, which trilinear sampling would introduce.
    static inline float3 sample_tetrahedral(texture3d<half, access::read> lut, float3 uvw, uint n) {
        float3 p = uvw * float(n - 1);
        uint3 i0 = min(uint3(floor(p)), uint3(n - 2));
        uint3 i1 = i0 + 1;
        float3 f = p - float3(i0);
        float3 c000 = fetch(lut, i0.x, i0.y, i0.z);
        float3 c111 = fetch(lut, i1.x, i1.y, i1.z);
        float3 result;
        if (f.r > f.g) {
            if (f.g > f.b) {
                float3 c100 = fetch(lut, i1.x, i0.y, i0.z);
                float3 c110 = fetch(lut, i1.x, i1.y, i0.z);
                result = (1.0f - f.r) * c000 + (f.r - f.g) * c100 + (f.g - f.b) * c110 + f.b * c111;
            } else if (f.r > f.b) {
                float3 c100 = fetch(lut, i1.x, i0.y, i0.z);
                float3 c101 = fetch(lut, i1.x, i0.y, i1.z);
                result = (1.0f - f.r) * c000 + (f.r - f.b) * c100 + (f.b - f.g) * c101 + f.g * c111;
            } else {
                float3 c001 = fetch(lut, i0.x, i0.y, i1.z);
                float3 c101 = fetch(lut, i1.x, i0.y, i1.z);
                result = (1.0f - f.b) * c000 + (f.b - f.r) * c001 + (f.r - f.g) * c101 + f.g * c111;
            }
        } else {
            if (f.b > f.g) {
                float3 c001 = fetch(lut, i0.x, i0.y, i1.z);
                float3 c011 = fetch(lut, i0.x, i1.y, i1.z);
                result = (1.0f - f.b) * c000 + (f.b - f.g) * c001 + (f.g - f.r) * c011 + f.r * c111;
            } else if (f.b > f.r) {
                float3 c010 = fetch(lut, i0.x, i1.y, i0.z);
                float3 c011 = fetch(lut, i0.x, i1.y, i1.z);
                result = (1.0f - f.g) * c000 + (f.g - f.b) * c010 + (f.b - f.r) * c011 + f.r * c111;
            } else {
                float3 c010 = fetch(lut, i0.x, i1.y, i0.z);
                float3 c110 = fetch(lut, i1.x, i1.y, i0.z);
                result = (1.0f - f.g) * c000 + (f.g - f.r) * c010 + (f.r - f.b) * c110 + f.b * c111;
            }
        }
        return result;
    }

    // Branchless tetrahedral interpolation for Schema 3 layer develop & structural dye-cloud print.
    static inline float3 sample_tetrahedral_fast(texture3d<half, access::read> lut, float3 uvw, uint n) {
        float3 p = uvw * float(n - 1);
        uint3 i0 = min(uint3(floor(p)), uint3(n - 2));
        uint3 i1 = i0 + 1;
        float3 f = p - float3(i0);
        float3 c000 = fetch(lut, i0.x, i0.y, i0.z);
        float3 c111 = fetch(lut, i1.x, i1.y, i1.z);
        bool rg = f.r > f.g, gb = f.g > f.b, rb = f.r > f.b;
        bool bg = f.b > f.g, br = f.b > f.r;
        uint3 m1 = rg ? (gb || rb ? uint3(i1.x, i0.y, i0.z) : uint3(i0.x, i0.y, i1.z))
                      : (bg       ? uint3(i0.x, i0.y, i1.z) : uint3(i0.x, i1.y, i0.z));
        uint3 m2 = rg ? (gb       ? uint3(i1.x, i1.y, i0.z) : uint3(i1.x, i0.y, i1.z))
                      : (bg || br ? uint3(i0.x, i1.y, i1.z) : uint3(i1.x, i1.y, i0.z));
        float fhi  = rg ? (gb || rb ? f.r : f.b) : (bg ? f.b : f.g);
        float fmid = rg ? (gb ? f.g : (rb ? f.b : f.r)) : (bg ? f.g : (br ? f.b : f.r));
        float flo  = rg ? (gb ? f.b : f.g) : (bg || br ? f.r : f.b);
        float3 cm1 = fetch(lut, m1.x, m1.y, m1.z);
        float3 cm2 = fetch(lut, m2.x, m2.y, m2.z);
        return (1.0f - fhi) * c000 + (fhi - fmid) * cm1 + (fmid - flo) * cm2 + flo * c111;
    }

    kernel void apply_lut3d(texture2d<half, access::read> inTexture [[texture(0)]],
                            texture2d<half, access::write> outTexture [[texture(1)]],
                            texture3d<half, access::read> lut [[texture(2)]],
                            texture2d<float, access::sample> toneBase [[texture(3)]],
                            constant LUTParams &params [[buffer(0)]],
                            constant ManualCurveParameters &manual [[buffer(1)]],
                            device const float *toneTables [[buffer(2)]],
                            \(presenceSceneSignature)
                            uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTexture.get_width() || gid.y >= outTexture.get_height()) { return; }
        float2 uv = (float2(gid) + 0.5f) / float2(outTexture.get_width(), outTexture.get_height());
        float4 pixel = float4(inTexture.read(gid));
        float3 encoded = encode_log(scene_at(float3(pixel.rgb), \(sceneArguments)), params);
        if (params.layer.mode == 2u) { outTexture.write(half4(half3(encoded), pixel.a), gid); return; }
        encoded = unit_lut_domain(encoded, params.domainMin.xyz, params.domainMax.xyz);
        float3 rgb = sample_tetrahedral(lut, encoded, params.lutSize);
        outTexture.write(half4(half3(rgb), pixel.a), gid);
    }

    static inline float3 paper_light(float3 input, texture3d<half,access::read> lut, constant PrintParams &p) {
        float3 light = sample_tetrahedral(lut, input, p.lutSize);
        // Split optical LUT values are log10 paper exposure. Scale before any half store.
        return p.domainMax.w < 0.f ? exp2(light * 3.321928095f - p.domainMin.w) : light;
    }

    static inline float3 paper_light_fast(float3 input, texture3d<half,access::read> lut, constant PrintParams &p) {
        float3 light = sample_tetrahedral_fast(lut, input, p.lutSize);
        return p.domainMax.w < 0.f ? exp2(light * 3.321928095f - p.domainMin.w) : light;
    }

    // The Print LUT pass. The input holds the negative's layer densities, already in the
    // LUT's 0...1 domain, so there is no log encoding here. The offset is lab balance and
    // print exposure: enlarger filtration, applied as a shift in density.
    //
    // Grain goes into the dye amounts here, before the Print LUT, so the paper's curve gives it
    // its gain and channel correlation and clipped whites carry none. Each layer's noise is the
    // sum of two unit-variance tiles over the square root of two, times that layer's sigma at
    // the pixel's own dye amount, times the output pitch's ratio and the grain amount.
    // `film` is the negative's own dye amounts, which set the grain's local strength; `amounts`
    // may carry capture sharpening's detail on top, and the grain is added to them. Sharpening
    // is the scan's crispness, not the film's density, so it moves neither the grain pattern nor
    // its strength (found in review: looked up from the sharpened amounts, the grain grew along
    // edges by up to 0.013 in dye units through Portra 400's table).
    static inline float3 print_amounts(float3 amounts, float3 film, uint2 gid,
                                       texture3d<half, access::read> lut,
                                       texture2d<half, access::read> grainA,
                                       texture2d<half, access::read> grainB,
                                       texture2d<half, access::read> sigmas,
                                       constant PrintParams &params) {
        if (params.grainScale > 0.0f) {
            uint wa = grainA.get_width(), wb = grainB.get_width();
            float3 a = float3(grainA.read(uint2((gid.x + params.grainAX) % wa, (gid.y + params.grainAY) % wa)).rgb);
            float3 b = float3(grainB.read(uint2((gid.x + params.grainBX) % wb, (gid.y + params.grainBY) % wb)).rgb);
            float last = float(params.sigmaCount - 1);
            uint3 index = uint3(clamp(film, 0.0f, 1.0f) * last + 0.5f);
            float3 sigma = float3(float(sigmas.read(uint2(index.r, 0)).r), float(sigmas.read(uint2(index.g, 0)).g),
                                  float(sigmas.read(uint2(index.b, 0)).b));
            if (params.silverContrast > 0.0f) {
                amounts.r += (a.r + b.r) * 0.70710678f * sigma.r * params.grainScale;
            } else if (params.monochromeGrain != 0u) {
                amounts += (a.r + b.r) * 0.70710678f * sigma * params.grainScale;
            } else {
                amounts += (a + b) * 0.70710678f * sigma * params.grainScale;
            }
        }
        if (params.silverContrast >= 16.f) {
            float h=params.domainMax.w-(amounts.r+params.offsetR-.5f)*params.domainMin.w;
            float t=clamp((h+1.5f)*(1023.f/4.f),0.f,1023.f);
            uint i=min(uint(t),1022u), g=uint(params.silverContrast)-16u;
            float d=mix(float(lut.read(uint3(i,g,0)).r),float(lut.read(uint3(i+1,g,0)).r),t-i);
            return float3(pow(10.f,-d));
        }
        if (params.silverContrast > 0.0f) {
            float silver = (amounts.r + params.offsetR - 0.5f) * params.silverContrast + 0.5f;
            float3 density = unit_lut_domain(float3(saturate(silver), 0.0f, 0.0f), params.domainMin.xyz, params.domainMax.xyz);
            return sample_tetrahedral(lut, density, params.lutSize);
        }
        float3 offset = float3(params.offsetR, params.offsetG, params.offsetB);
        float3 density = saturate(amounts + offset);
        density = unit_lut_domain(density, params.domainMin.xyz, params.domainMax.xyz);
        return paper_light(density, lut, params);
    }

    kernel void apply_print_lut(texture2d<half, access::read> inTexture [[texture(0)]],
                                texture2d<half, access::write> outTexture [[texture(1)]],
                                texture3d<half, access::read> lut [[texture(2)]],
                                texture2d<half, access::read> grainA [[texture(3)]],
                                texture2d<half, access::read> grainB [[texture(4)]],
                                texture2d<half, access::read> sigmas [[texture(5)]],
                                constant PrintParams &params [[buffer(0)]],
                                constant ManualCurveParameters &manual [[buffer(2)]],
                                constant PresencePrintParameters &presencePrint [[buffer(6)]],
                                texture2d<float, access::read> curves [[texture(6)]],
                                constant ToneCurveParameters &curveParams [[buffer(3)]],
                                uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTexture.get_width() || gid.y >= outTexture.get_height()) { return; }
        half4 pixel = inTexture.read(gid);
        float3 rgb = print_amounts(float3(pixel.rgb), float3(pixel.rgb), gid, lut, grainA, grainB, sigmas, params);
        half3 stored = print_storage(tone_curves(manual_print(presence_print(rgb, presencePrint), manual), curves, curveParams), curveParams);
        outTexture.write(half4(silver_storage(stored, params), pixel.a), gid);
    }

    // The same with capture sharpening first (CaptureSharpening): two unsharp masks on a
    // luminance of the dye amounts, the sensor's and the decoder scaling's, their detail summed,
    // softly thresholded and added to all three layers, before grain. `weights` holds the first
    // kernel's taps, then the second's. Each 16 by 16 threadgroup loads its tile's luminance
    // with a margin into threadgroup memory and blurs it across and then down, so the pass
    // needs no frame-sized texture of its own. Beyond the frame the edge pixels repeat.
    #define SHARPEN_TILE 16
    #define SHARPEN_MAX_RADIUS 6
    #define SHARPEN_SPAN (SHARPEN_TILE + 2 * SHARPEN_MAX_RADIUS)

    kernel void apply_print_lut_sharpened(texture2d<half, access::read> inTexture [[texture(0)]],
                                          texture2d<half, access::write> outTexture [[texture(1)]],
                                          texture3d<half, access::read> lut [[texture(2)]],
                                          texture2d<half, access::read> grainA [[texture(3)]],
                                          texture2d<half, access::read> grainB [[texture(4)]],
                                          texture2d<half, access::read> sigmas [[texture(5)]],
                                          constant PrintParams &params [[buffer(0)]],
                                          constant float *weights [[buffer(1)]],
                                          constant ManualCurveParameters &manual [[buffer(2)]],
                                          constant PresencePrintParameters &presencePrint [[buffer(6)]],
                                          texture2d<float, access::read> curves [[texture(6)]],
                                          constant ToneCurveParameters &curveParams [[buffer(3)]],
                                          uint2 gid [[thread_position_in_grid]],
                                          uint2 lid [[thread_position_in_threadgroup]],
                                          uint2 group [[threadgroup_position_in_grid]]) {
        threadgroup float luma[SHARPEN_SPAN * SHARPEN_SPAN];
        threadgroup float across1[SHARPEN_SPAN * SHARPEN_TILE];
        int w = int(inTexture.get_width()), h = int(inTexture.get_height());
        int r1 = int(params.sharpenRadius), r2 = int(params.scalingRadius);
        int sr = max(r1, r2);
        int span = SHARPEN_TILE + 2 * sr;
        constant float *weights2 = weights + 2 * r1 + 1;
        float3 lw = float3(params.lumaR, params.lumaG, params.lumaB);
        int2 origin = int2(group) * SHARPEN_TILE - sr;
        bool inBounds = int(gid.x) < w && int(gid.y) < h;
        half4 pixel = inTexture.read(gid);
        float centre = inBounds ? dot(float3(pixel.rgb), lw)
            : dot(float3(inTexture.read(uint2(min(int(gid.x), w - 1), min(int(gid.y), h - 1))).rgb), lw);
        luma[(int(lid.y) + sr) * span + int(lid.x) + sr] = centre;
        uint first = lid.y * SHARPEN_TILE + lid.x;
        // Load only the border apron around the 16x16 center with zero integer division.
        if (int(lid.y) < 2 * sr) {
            int ly = int(lid.y) < sr ? int(lid.y) : (int(lid.y) + SHARPEN_TILE);
            int sy = clamp(origin.y + ly, 0, h - 1);
            int sx0 = clamp(origin.x + int(lid.x), 0, w - 1);
            luma[ly * span + int(lid.x)] = dot(float3(inTexture.read(uint2(sx0, sy)).rgb), lw);
            int lx1 = int(lid.x) + SHARPEN_TILE;
            if (lx1 < span) {
                int sx1 = clamp(origin.x + lx1, 0, w - 1);
                luma[ly * span + lx1] = dot(float3(inTexture.read(uint2(sx1, sy)).rgb), lw);
            }
        }
        if (int(lid.x) < 2 * sr) {
            int lx = int(lid.x) < sr ? int(lid.x) : (int(lid.x) + SHARPEN_TILE);
            int ly = int(lid.y) + sr;
            int sx = clamp(origin.x + lx, 0, w - 1);
            int sy = clamp(origin.y + ly, 0, h - 1);
            luma[ly * span + lx] = dot(float3(inTexture.read(uint2(sx, sy)).rgb), lw);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        float blurred1 = centre;
        if (r1 > 0) {
            int hRows = SHARPEN_TILE + 2 * r1;
            int yShift = sr - r1;
            for (int i = int(first); i < hRows * SHARPEN_TILE; i += SHARPEN_TILE * SHARPEN_TILE) {
                int hy = i >> 4, hx = i & 15;
                int row = (hy + yShift) * span + hx + sr;
                float sum1 = 0.0f;
                for (int k = -r1; k <= r1; k++) { sum1 += weights[k + r1] * luma[row + k]; }
                across1[i] = sum1;
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (inBounds) {
                int column = (int(lid.y) + r1) * SHARPEN_TILE + int(lid.x);
                blurred1 = 0.0f;
                for (int k = -r1; k <= r1; k++) { blurred1 += weights[k + r1] * across1[column + k * SHARPEN_TILE]; }
            }
        }
        float blurred2 = centre;
        if (r2 > 0) {
            threadgroup_barrier(mem_flags::mem_threadgroup);
            int hRows = SHARPEN_TILE + 2 * r2;
            int yShift = sr - r2;
            for (int i = int(first); i < hRows * SHARPEN_TILE; i += SHARPEN_TILE * SHARPEN_TILE) {
                int hy = i >> 4, hx = i & 15;
                int row = (hy + yShift) * span + hx + sr;
                float sum2 = 0.0f;
                for (int k = -r2; k <= r2; k++) { sum2 += weights2[k + r2] * luma[row + k]; }
                across1[i] = sum2;
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (inBounds) {
                int column = (int(lid.y) + r2) * SHARPEN_TILE + int(lid.x);
                blurred2 = 0.0f;
                for (int k = -r2; k <= r2; k++) { blurred2 += weights2[k + r2] * across1[column + k * SHARPEN_TILE]; }
            }
        }
        if (!inBounds) { return; }
        float detail = params.sharpenAmount * (centre - blurred1) + params.scalingAmount * (centre - blurred2);
        float squared = detail * detail;
        float threshold = params.sharpenThreshold;
        detail *= squared / max(squared + threshold * threshold, 1e-20f);
        float3 rgb = print_amounts(float3(pixel.rgb) + detail, float3(pixel.rgb), gid, lut, grainA, grainB, sigmas, params);
        half3 stored = print_storage(tone_curves(manual_print(presence_print(rgb, presencePrint), manual), curves, curveParams), curveParams);
        outTexture.write(half4(silver_storage(stored, params), pixel.a), gid);
    }

    // Grain noise tiles (GrainField). A counter hash gives each pixel and layer its own
    // Gaussian value by Box-Muller; a separable blur by the dye clouds' kernel wraps at the
    // tile's edge so the tile repeats without a seam; the two cloud fields are summed and
    // scaled to unit variance.
    static inline uint grain_hash(uint x) {
        x ^= x >> 16; x *= 0x7feb352du; x ^= x >> 15; x *= 0x846ca68bu; x ^= x >> 16;
        return x;
    }

    static inline float grain_uniform(uint h) { return (float(h >> 8) + 0.5f) / 16777216.0f; }

    kernel void grain_noise(texture2d<float, access::write> out [[texture(0)]],
                            constant uint &seed [[buffer(0)]],
                            uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= out.get_width() || gid.y >= out.get_height()) { return; }
        uint base = grain_hash(seed ^ grain_hash(gid.x ^ grain_hash(gid.y + 0x632be59bu)));
        float3 value;
        for (uint k = 0; k < 3; k++) {
            float u1 = grain_uniform(grain_hash(base + 2u * k + 1u));
            float u2 = grain_uniform(grain_hash(base + 2u * k + 2u + 0x9e3779b9u));
            value[k] = sqrt(-2.0f * log(u1)) * cos(6.28318531f * u2);
        }
        out.write(float4(value, 1.0f), gid);
    }

    struct GrainBlurParams {
        uint radius;
        uint horizontal;
    };

    kernel void grain_blur(texture2d<float, access::read> source [[texture(0)]],
                           texture2d<float, access::write> out [[texture(1)]],
                           constant float *weights [[buffer(0)]],
                           constant GrainBlurParams &params [[buffer(1)]],
                           uint2 gid [[thread_position_in_grid]]) {
        int w = int(source.get_width()), h = int(source.get_height());
        if (int(gid.x) >= w || int(gid.y) >= h) { return; }
        int r = int(params.radius);
        float3 sum = float3(0.0f);
        for (int k = -r; k <= r; k++) {
            uint2 p = params.horizontal != 0 ? uint2((int(gid.x) + k + w) % w, gid.y)
                                             : uint2(gid.x, (int(gid.y) + k + h) % h);
            sum += weights[k + r] * source.read(p).rgb;
        }
        out.write(float4(sum, 1.0f), gid);
    }

    kernel void grain_combine(texture2d<float, access::read> a [[texture(0)]],
                              texture2d<float, access::read> b [[texture(1)]],
                              texture2d<half, access::write> out [[texture(2)]],
                              constant float &scale [[buffer(0)]],
                              uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= out.get_width() || gid.y >= out.get_height()) { return; }
        out.write(half4(half3((a.read(gid).rgb + b.read(gid).rgb) * scale), 1.0h), gid);
    }

    // Halation (HalationField). The source: each pixel's light, times the Rated at gain, past
    // a soft knee at threshold, averaged over the exact footprint of each field pixel. A frame
    // pixel cut by a footprint edge contributes in proportion to its overlap, so a small specular
    // highlight keeps its energy wherever it falls.
    struct HalationSourceParams {
        float threshold;
        float knee;
        float gain;
        float storageScale;
    };

    kernel void halation_source(texture2d<half, access::read> frame [[texture(0)]],
                                texture2d<half, access::write> out [[texture(1)]],
                                texture2d<float, access::sample> toneBase [[texture(2)]],
                                constant HalationSourceParams &p [[buffer(0)]],
                                constant ManualCurveParameters &manual [[buffer(1)]],
                                device const float *toneTables [[buffer(2)]],
                                \(presenceSceneSignature)
                                uint2 gid [[thread_position_in_grid]]) {
        uint ow = out.get_width(), oh = out.get_height();
        if (gid.x >= ow || gid.y >= oh) { return; }
        uint fw = frame.get_width(), fh = frame.get_height();
        // As in area_resize, the edges lie on an integer grid where frame pixels are ow by oh
        // and field pixels are fw by fh. Convert each overlap back to a share of a frame pixel.
        uint x0 = gid.x * fw, x1 = x0 + fw, y0 = gid.y * fh, y1 = y0 + fh;
        uint ix1 = (x1 + ow - 1) / ow, iy1 = (y1 + oh - 1) / oh;
        float3 sum = float3(0.0f);
        for (uint y = y0 / oh; y < iy1; y++) {
            float wy = float(min((y + 1) * oh, y1) - max(y * oh, y0)) / float(oh);
            for (uint x = x0 / ow; x < ix1; x++) {
                float wx = float(min((x + 1) * ow, x1) - max(x * ow, x0)) / float(ow);
                float2 uv = (float2(x, y) + 0.5f) / float2(fw, fh);
                float3 adjusted = scene_at(float3(frame.read(uint2(x, y)).rgb), \(sceneArguments));
                float3 v = max(adjusted, float3(0.0f)) * p.gain;
                float3 d = v - p.threshold;
                float3 soft = (d + p.knee) * (d + p.knee) / (4.0f * p.knee);
                float3 excess = select(select(soft, d, d > p.knee), float3(0.0f), d < -p.knee);
                sum += (wx * wy) * excess;
            }
        }
        float area = (float(fw) / float(ow)) * (float(fh) / float(oh));
        float3 averaged = sum / area;
        if (p.storageScale != 1.0f) { averaged *= p.storageScale; }
        out.write(half4(float4(averaged, 1.0f)), gid);
    }

    // The Negative LUT pass with the frame's halation added back in linear light first, read
    // from the low-resolution field with bilinear filtering.
    kernel void apply_lut3d_halation(texture2d<half, access::read> inTexture [[texture(0)]],
                                     texture2d<half, access::write> outTexture [[texture(1)]],
                                     texture3d<half, access::read> lut [[texture(2)]],
                                     texture2d<float, access::sample> halation [[texture(3)]],
                                     texture2d<float, access::sample> toneBase [[texture(4)]],
                                     constant LUTParams &params [[buffer(0)]],
                                     constant ManualCurveParameters &manual [[buffer(1)]],
                                     device const float *toneTables [[buffer(2)]],
                                     \(presenceSceneSignature)
                                     uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTexture.get_width() || gid.y >= outTexture.get_height()) { return; }
        constexpr sampler field(filter::linear, address::clamp_to_edge, coord::normalized);
        float2 uv = (float2(gid) + 0.5f) / float2(outTexture.get_width(), outTexture.get_height());
        float4 pixel = float4(inTexture.read(gid));
        float3 linear = scene_at(float3(pixel.rgb), \(sceneArguments));
        float3 encoded = params.layer.mode == 0u ? encode_log(linear + halation.sample(field, uv).rgb, params)
            : layer_return_address(linear, layer_up(halation,gid,int2(inTexture.get_width(),inTexture.get_height())), params);
        encoded = unit_lut_domain(encoded, params.domainMin.xyz, params.domainMax.xyz);
        float3 rgb = sample_tetrahedral(lut, encoded, params.lutSize);
        outTexture.write(half4(half3(rgb), pixel.a), gid);
    }

    // The halo: the blurred sources summed with their weights, which already carry the
    // strength, the channel shares and the inverse of the Rated at gain. Capped at the largest
    // finite half float: strong halation (such as the control at 200) or bright exposure can raise
    // the halo past half's range, which is white on any stock; an infinite texel in the field
    // would meet a sampler's zero weight in the Negative LUT pass and make a pixel beside it NaN.
    struct HalationMixParams {
        float w0; float w1; float w2; float w3; float w4; float w5;
        float red; float green;
    };

    kernel void halation_mix(texture2d<float, access::read> b0 [[texture(0)]],
                             texture2d<float, access::read> b1 [[texture(1)]],
                             texture2d<float, access::read> b2 [[texture(2)]],
                             texture2d<float, access::read> b3 [[texture(3)]],
                             texture2d<float, access::read> b4 [[texture(4)]],
                             texture2d<float, access::read> b5 [[texture(5)]],
                             texture2d<half, access::write> out [[texture(6)]],
                             constant HalationMixParams &p [[buffer(0)]],
                             uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= out.get_width() || gid.y >= out.get_height()) { return; }
        float3 sum = p.w0 * b0.read(gid).rgb + p.w1 * b1.read(gid).rgb + p.w2 * b2.read(gid).rgb
                   + p.w3 * b3.read(gid).rgb + p.w4 * b4.read(gid).rgb + p.w5 * b5.read(gid).rgb;
        out.write(half4(float4(min(sum.r * p.red, 65504.0f), min(sum.g * p.green, 65504.0f), 0.0f, 1.0f)), gid);
    }

    // Area resize (AreaResize): the source mapped exactly onto the output, each output pixel
    // the mean of the source area it covers, the pixels its edges cut through weighted by the
    // share of them inside. Never rings, and keeps a flat field and the image's mean.
    // Positions are whole numbers in units of 1 / (source side * output side): a source pixel is
    // `ow` units across and an output pixel `sw`, so every weight is exact and an output
    // pixel's weights add up to exactly sw by sh.
    kernel void area_resize(texture2d<float, access::read> source [[texture(0)]],
                            texture2d<half, access::write> out [[texture(1)]],
                            uint2 gid [[thread_position_in_grid]]) {
        uint ow = out.get_width(), oh = out.get_height();
        if (gid.x >= ow || gid.y >= oh) { return; }
        uint sw = source.get_width(), sh = source.get_height();
        uint x0 = gid.x * sw, x1 = x0 + sw, y0 = gid.y * sh, y1 = y0 + sh;
        uint ix1 = min((x1 + ow - 1) / ow, sw), iy1 = min((y1 + oh - 1) / oh, sh);
        float4 sum = float4(0.0f);
        for (uint y = y0 / oh; y < iy1; y++) {
            float wy = float(min((y + 1) * oh, y1) - max(y * oh, y0));
            float4 row = float4(0.0f);
            for (uint x = x0 / ow; x < ix1; x++) {
                row += float(min((x + 1) * ow, x1) - max(x * ow, x0)) * source.read(uint2(x, y));
            }
            sum += wy * row;
        }
        // Converted here, to the nearest half: the texture's own conversion rounds toward zero,
        // which moved a flat field down a step.
        out.write(half4(sum / (float(sw) * float(sh))), gid);
    }

    // Area resize a piece at a time (AreaResize.Pieces), for a source never held whole:
    // `area_resize` over the source pixels of one piece, which sits at `origin` in a source
    // `source` pixels across, its sums added to those the pieces before it left, a float4 an
    // output pixel in rows of `output.x`. Dispatched over the output pixels the piece reaches,
    // from `first`. A pixel inside one piece is summed as `area_resize` sums it; a pixel pieces
    // share is summed in parts.
    struct AreaResizePiece {
        uint2 origin;
        uint2 source;
        uint2 output;
        uint2 first;
    };

    kernel void area_resize_add(texture2d<float, access::read> piece [[texture(0)]],
                                device float4 *sums [[buffer(0)]],
                                constant AreaResizePiece &p [[buffer(1)]],
                                uint2 gid [[thread_position_in_grid]]) {
        uint2 o = p.first + gid;
        uint ow = p.output.x, oh = p.output.y;
        if (o.x >= ow || o.y >= oh) { return; }
        uint sw = p.source.x, sh = p.source.y;
        uint x0 = o.x * sw, x1 = x0 + sw, y0 = o.y * sh, y1 = y0 + sh;
        uint ix0 = max(x0 / ow, p.origin.x), ix1 = min(min((x1 + ow - 1) / ow, sw), p.origin.x + piece.get_width());
        uint iy0 = max(y0 / oh, p.origin.y), iy1 = min(min((y1 + oh - 1) / oh, sh), p.origin.y + piece.get_height());
        if (ix0 >= ix1 || iy0 >= iy1) { return; }
        float4 sum = float4(0.0f);
        for (uint y = iy0; y < iy1; y++) {
            float wy = float(min((y + 1) * oh, y1) - max(y * oh, y0));
            float4 row = float4(0.0f);
            for (uint x = ix0; x < ix1; x++) {
                row += float(min((x + 1) * ow, x1) - max(x * ow, x0)) * piece.read(uint2(x - p.origin.x, y - p.origin.y));
            }
            sum += wy * row;
        }
        sums[o.y * ow + o.x] += sum;
    }

    // The pieces' sums as `area_resize` finishes its own.
    kernel void area_resize_finish(device const float4 *sums [[buffer(0)]],
                                   constant uint2 &source [[buffer(1)]],
                                   texture2d<half, access::write> out [[texture(0)]],
                                   uint2 gid [[thread_position_in_grid]]) {
        uint ow = out.get_width(), oh = out.get_height();
        if (gid.x >= ow || gid.y >= oh) { return; }
        out.write(half4(sums[gid.y * ow + gid.x] / (float(source.x) * float(source.y))), gid);
    }

    static inline float2 layer_excess2(float2 e, float threshold, float knee, float twoKnee, float inv4Knee) {
        float2 d = e - threshold;
        float2 t = clamp(d + knee, 0.f, twoKnee);
        return max(d - knee, 0.f) + t * t * inv4Knee;
    }
    struct LayerRestrictParams {
        float threshold;
        float invScale;
        uint unitWeights;
        uint unused;
    };
    kernel void layer_restrict(texture2d<float,access::read> input [[texture(0)]],
                               texture2d<float,access::write> out [[texture(1)]],
                               device const float *wx [[buffer(0)]], device const float *wy [[buffer(1)]],
                               constant LayerRestrictParams &p [[buffer(2)]], uint2 id [[thread_position_in_grid]]) {
        int2 nf(input.get_width(),input.get_height()), nc(out.get_width(),out.get_height());
        if (int(id.x) >= nc.x || int(id.y) >= nc.y) { return; }
        int2 lo=max(int2(0),((2*int2(id)-1)*nf)/(2*nc)-1);
        int2 hi=min(nf,((2*int2(id)+3)*nf)/(2*nc)+1);
        float knee = p.threshold * (exp2(0.25f) - exp2(-0.25f));
        float twoKnee = 2.f * knee;
        float inv4Knee = knee > 0.f ? 0.25f / knee : 0.f;
        float2 sum(0.f); float area=0.f;
        for (int y=lo.y; y<hi.y; ++y) {
            float v=(p.unitWeights ? 1.f : wy[y])*axis_weight(y,id.y,nf.y,nc.y);
            if (v == 0.f) { continue; }
            float2 rowSum(0.f); float rowArea=0.f;
            for (int x=lo.x; x<hi.x; ++x) {
                float w=(p.unitWeights ? 1.f : wx[x])*axis_weight(x,id.x,nf.x,nc.x);
                if (w == 0.f) { continue; }
                float2 e=input.read(uint2(x,y)).rg;
                if (p.threshold>0.f) { e=layer_excess2(e*p.invScale,p.threshold,knee,twoKnee,inv4Knee); }
                rowSum+=w*e; rowArea+=w;
            }
            sum+=v*rowSum; area+=v*rowArea;
        }
        out.write(float4(sum/area,0,1),id);
    }
    kernel void layer_restrict_tile(texture2d<float,access::read> input [[texture(0)]],
                                    texture2d<float,access::write> out [[texture(1)]],
                                    device const float *wx [[buffer(0)]], device const float *wy [[buffer(1)]],
                                    constant LayerRestrictParams &p [[buffer(2)]],
                                    uint2 tgid [[threadgroup_position_in_grid]],
                                    uint2 tid [[thread_position_in_threadgroup]]) {
        threadgroup float2 tgSum[32 * 16];
        threadgroup float tgArea[32 * 16];
        int2 nf(input.get_width(), input.get_height()), nc(out.get_width(), out.get_height());
        int tileCx0 = int(tgid.x) * 4, tileCy0 = int(tgid.y) * 8;
        int tileCx1 = min(tileCx0 + 4, nc.x), tileCy1 = min(tileCy0 + 8, nc.y);
        int loX = max(0, ((2 * tileCx0 - 1) * nf.x) / (2 * nc.x) - 1);
        int hiX = min(nf.x, ((2 * (tileCx1 - 1) + 3) * nf.x) / (2 * nc.x) + 1);
        int loY = max(0, ((2 * tileCy0 - 1) * nf.y) / (2 * nc.y) - 1);
        int hiY = min(nf.y, ((2 * (tileCy1 - 1) + 3) * nf.y) / (2 * nc.y) + 1);
        float knee = p.threshold * (exp2(0.25f) - exp2(-0.25f));
        float twoKnee = 2.f * knee;
        float inv4Knee = knee > 0.f ? 0.25f / knee : 0.f;
        float2 colSum[8] = { float2(0.f), float2(0.f), float2(0.f), float2(0.f),
                             float2(0.f), float2(0.f), float2(0.f), float2(0.f) };
        float colArea[8] = { 0.f, 0.f, 0.f, 0.f, 0.f, 0.f, 0.f, 0.f };
        for (int fy = loY + int(tid.y); fy < hiY; fy += 16) {
            float2 rowSum[4] = { float2(0.f), float2(0.f), float2(0.f), float2(0.f) };
            float rowArea[4] = { 0.f, 0.f, 0.f, 0.f };
            for (int fx = loX + int(tid.x); fx < hiX; fx += 16) {
                float2 px = layer_position(fx, nf.x, nc.x);
                int b0 = clamp(int(px.x), 0, nc.x - 1) - tileCx0;
                int b1 = clamp(int(px.x) + 1, 0, nc.x - 1) - tileCx0;
                if ((b0 >= 0 && b0 < 4) || (b1 >= 0 && b1 < 4)) {
                    float2 e = input.read(uint2(fx, fy)).rg;
                    if (p.threshold > 0.f) { e = layer_excess2(e * p.invScale, p.threshold, knee, twoKnee, inv4Knee); }
                    float wfx = p.unitWeights ? 1.f : wx[fx];
                    if (b0 >= 0 && b0 < 4) {
                        float w0 = wfx * (1.f - px.y);
                        rowSum[b0] += w0 * e; rowArea[b0] += w0;
                    }
                    if (b1 >= 0 && b1 < 4) {
                        float w1 = wfx * px.y;
                        rowSum[b1] += w1 * e; rowArea[b1] += w1;
                    }
                }
            }
            for (int k = 0; k < 4; k++) {
                float2 s = rowSum[k];
                float a = rowArea[k];
                s += simd_shuffle_xor(s, 1u); a += simd_shuffle_xor(a, 1u);
                s += simd_shuffle_xor(s, 2u); a += simd_shuffle_xor(a, 2u);
                s += simd_shuffle_xor(s, 4u); a += simd_shuffle_xor(a, 4u);
                s += simd_shuffle_xor(s, 8u); a += simd_shuffle_xor(a, 8u);
                rowSum[k] = s; rowArea[k] = a;
            }
            if (tid.x < 4u) {
                float2 rSum = rowSum[tid.x];
                float rArea = rowArea[tid.x];
                float2 py = layer_position(fy, nf.y, nc.y);
                int cy0 = clamp(int(py.x), 0, nc.y - 1) - tileCy0;
                int cy1 = clamp(int(py.x) + 1, 0, nc.y - 1) - tileCy0;
                float wfy = p.unitWeights ? 1.f : wy[fy];
                if (cy0 >= 0 && cy0 < 8) {
                    float wy0 = wfy * (1.f - py.y);
                    colSum[cy0] += wy0 * rSum; colArea[cy0] += wy0 * rArea;
                }
                if (cy1 >= 0 && cy1 < 8) {
                    float wy1 = wfy * py.y;
                    colSum[cy1] += wy1 * rSum; colArea[cy1] += wy1 * rArea;
                }
            }
        }
        if (tid.x < 4u) {
            for (int ky = 0; ky < 8; ky++) {
                uint slot = (uint(ky) * 4u + tid.x) * 16u + tid.y;
                tgSum[slot] = colSum[ky];
                tgArea[slot] = colArea[ky];
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        uint linear = tid.y * 16u + tid.x;
        if (linear < 32u) {
            int kx = int(linear & 3u), ky = int(linear >> 2);
            int cx = tileCx0 + kx, cy = tileCy0 + ky;
            if (cx < nc.x && cy < nc.y) {
                float2 s(0.f); float a = 0.f;
                uint base = linear * 16u;
                for (uint t = 0u; t < 16u; t++) { s += tgSum[base + t]; a += tgArea[base + t]; }
                out.write(float4(s / a, 0.f, 1.f), uint2(cx, cy));
            }
        }
    }
    static inline int reflect_cell(int i,int n) {
        int p=i%(2*n); if(p<0) p+=2*n;
        return min(p,2*n-1-p);
    }
    struct LayerScatterParams {
        int radius;
        float wA;
        float wB;
        uint flags; // bit 0: hasA, bit 1: uniformX, bit 2: uniformY
    };
    kernel void layer_scatter_x(texture2d<float,access::read> input [[texture(0)]],
                                texture2d<float,access::write> out [[texture(1)]],
                                constant float2 *taps [[buffer(0)]],
                                constant LayerScatterParams &p [[buffer(1)]],
                                device const float *wx [[buffer(2)]],
                                uint2 tgid [[threadgroup_position_in_grid]],
                                uint2 tid [[thread_position_in_threadgroup]]) {
        threadgroup float2 tgIn[8 * 96];
        threadgroup float tgW[96];
        int2 n(input.get_width(), input.get_height());
        int r = p.radius;
        int spanX = 32 + 2 * r;
        int tileX0 = int(tgid.x) * 32;
        int y = int(tgid.y) * 8 + int(tid.y);
        bool hasA = (p.flags & 1u) != 0u;
        bool uniformX = (p.flags & 2u) != 0u;
        for (int gx = int(tid.x); gx < spanX; gx += 32) {
            int sx = reflect_cell(tileX0 - r + gx, n.x);
            if (y < n.y) { tgIn[int(tid.y) * 96 + gx] = input.read(uint2(sx, y)).rg; }
            if (tid.y == 0u && !uniformX) { tgW[gx] = wx[sx]; }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        int x = tileX0 + int(tid.x);
        if (x >= n.x || y >= n.y) { return; }
        int lx = int(tid.x) + r;
        int rowBase = int(tid.y) * 96 + lx;
        float invArea = uniformX ? 1.f : (1.f / tgW[lx]);
        float2 sumA(0.f), sumB(0.f);
        float stayA = 0.f, stayB = 0.f;
        for (int i = -r; i <= r; i++) {
            float2 tap = taps[abs(i)];
            float2 val = tgIn[rowBase + i];
            float ratio = uniformX ? 1.f : min(1.f, tgW[lx + i] * invArea);
            if (hasA) {
                float bA = tap.x * ratio;
                sumA += bA * val;
                stayA += tap.x - bA;
            }
            float bB = tap.y * ratio;
            sumB += bB * val;
            stayB += tap.y - bB;
        }
        float2 center = tgIn[rowBase];
        if (hasA) { sumA += stayA * center; }
        sumB += stayB * center;
        out.write(float4(sumA, sumB), uint2(x, y));
    }
    kernel void layer_scatter_y(texture2d<float,access::read> input [[texture(0)]],
                                texture2d<float,access::write> out [[texture(1)]],
                                constant float2 *taps [[buffer(0)]],
                                constant LayerScatterParams &p [[buffer(1)]],
                                device const float *wy [[buffer(2)]],
                                uint2 tgid [[threadgroup_position_in_grid]],
                                uint2 tid [[thread_position_in_threadgroup]]) {
        threadgroup float4 tgIn[80 * 8];
        threadgroup float tgW[80];
        int2 n(input.get_width(), input.get_height());
        int r = p.radius;
        int spanY = 16 + 2 * r;
        int x = int(tgid.x) * 8 + int(tid.x);
        int tileY0 = int(tgid.y) * 16;
        bool hasA = (p.flags & 1u) != 0u;
        bool uniformY = (p.flags & 4u) != 0u;
        for (int gy = int(tid.y); gy < spanY; gy += 16) {
            int sy = reflect_cell(tileY0 - r + gy, n.y);
            if (x < n.x) { tgIn[gy * 8 + int(tid.x)] = input.read(uint2(x, sy)); }
            if (tid.x == 0u && !uniformY) { tgW[gy] = wy[sy]; }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        int y = tileY0 + int(tid.y);
        if (x >= n.x || y >= n.y) { return; }
        int ly = int(tid.y) + r;
        float invArea = uniformY ? 1.f : (1.f / tgW[ly]);
        float2 sumA(0.f), sumB(0.f);
        float stayA = 0.f, stayB = 0.f;
        for (int j = -r; j <= r; j++) {
            float2 tap = taps[abs(j)];
            float4 val = tgIn[(ly + j) * 8 + int(tid.x)];
            float ratio = uniformY ? 1.f : min(1.f, tgW[ly + j] * invArea);
            if (hasA) {
                float bA = tap.x * ratio;
                sumA += bA * val.xy;
                stayA += tap.x - bA;
            }
            float bB = tap.y * ratio;
            sumB += bB * val.zw;
            stayB += tap.y - bB;
        }
        float4 center = tgIn[ly * 8 + int(tid.x)];
        if (hasA) { sumA += stayA * center.xy; }
        sumB += stayB * center.zw;
        float2 outVal = hasA ? (p.wA * sumA + p.wB * sumB) : (p.wB * sumB);
        out.write(float4(outVal, 0.f, 1.f), uint2(x, y));
    }
    kernel void layer_scatter(texture2d<float,access::read> input [[texture(0)]],
                              texture2d<float,access::write> out [[texture(1)]],
                              device const float *taps [[buffer(0)]], constant int &radius [[buffer(1)]],
                              device const float *wx [[buffer(2)]], device const float *wy [[buffer(3)]],
                              uint2 id [[thread_position_in_grid]]) {
        int2 n(input.get_width(),input.get_height());
        if (int(id.x) >= n.x || int(id.y) >= n.y) { return; }
        float invArea = 1.f / (wx[id.x]*wy[id.y]), stay=0;
        float2 sum(0.f);
        int side = 2 * radius + 1;
        for(int j=-radius;j<=radius;j++){
            int y=reflect_cell(int(id.y)+j,n.y);
            float wyInv = wy[y] * invArea;
            int rowOff = (j + radius) * side + radius;
            for(int i=-radius;i<=radius;i++){
                int x=reflect_cell(int(id.x)+i,n.x);
                float a=taps[rowOff + i];
                // Detailed balance for the effective areas. Rejected mass stays in this cell.
                float b=a*min(1.f,wx[x]*wyInv);
                sum+=b*input.read(uint2(x,y)).rg;
                stay+=a-b;
            }
        }
        out.write(float4(sum+stay*input.read(id).rg,0,1),id);
    }
    kernel void layer_accumulate(texture2d<float,access::read> smaller [[texture(0)]],
                                 texture2d<float,access::read_write> out [[texture(1)]],
                                 constant uint &hasScatter [[buffer(0)]],
                                 uint2 id [[thread_position_in_grid]]) {
        float2 v=layer_up(smaller,id,int2(out.get_width(),out.get_height()));
        if (hasScatter) { v+=out.read(id).rg; }
        out.write(float4(v,0,1),id);
    }
    kernel void layer_develop(texture2d<float,access::read_write> surface [[texture(0)]],
                              texture2d<float,access::sample> halo [[texture(1)]],
                              texture3d<half,access::read> lut [[texture(2)]],
                              constant LUTParams &p [[buffer(0)]], constant float4 &transport [[buffer(1)]],
                              uint2 id [[thread_position_in_grid]]) {
        uint w = surface.get_width(), h = surface.get_height();
        if (id.x >= w || id.y >= h) { return; }
        float4 pixel=surface.read(id);
        float3 e=pixel.rgb*(1.f/p.layer.storageScale);
        if(transport.w>0.f) {
            constexpr sampler s(filter::linear, address::clamp_to_edge, coord::normalized);
            float2 returned = halo.sample(s, (float2(id) + 0.5f) / float2(w, h)).rg;
            float knee = transport.w * (exp2(0.25f) - exp2(-0.25f));
            float2 ex = layer_excess2(e.rg, transport.w, knee, 2.f * knee, 0.25f / knee);
            e.rg += transport.xy * (returned - ex);
        }
        float3 raw=layer_address(e,p);
        if(p.silverR>0.f) { raw=float3(saturate((log2(max(e.x,1e-6f)/p.midGray)-p.logMin)/(p.logMax-p.logMin))); }
        float3 uvw=unit_lut_domain(raw,p.domainMin.xyz,p.domainMax.xyz);
        surface.write(float4(sample_tetrahedral_fast(lut,uvw,p.lutSize),pixel.a),id);
    }
    kernel void layer_develop_half(texture2d<half,access::read_write> surface [[texture(0)]],
                                   texture2d<float,access::sample> halo [[texture(1)]],
                                   texture3d<half,access::read> lut [[texture(2)]],
                                   constant LUTParams &p [[buffer(0)]], constant float4 &transport [[buffer(1)]],
                                   uint2 id [[thread_position_in_grid]]) {
        uint w = surface.get_width(), h = surface.get_height();
        if (id.x >= w || id.y >= h) { return; }
        half4 pixel=surface.read(id);
        float3 e=float3(pixel.rgb)*(1.f/p.layer.storageScale);
        if(transport.w>0.f) {
            constexpr sampler s(filter::linear, address::clamp_to_edge, coord::normalized);
            float2 returned = halo.sample(s, (float2(id) + 0.5f) / float2(w, h)).rg;
            float knee = transport.w * (exp2(0.25f) - exp2(-0.25f));
            float2 ex = layer_excess2(e.rg, transport.w, knee, 2.f * knee, 0.25f / knee);
            e.rg += transport.xy * (returned - ex);
        }
        float3 raw=layer_address(e,p);
        if(p.silverR>0.f) { raw=float3(saturate((log2(max(e.x,1e-6f)/p.midGray)-p.logMin)/(p.logMax-p.logMin))); }
        float3 uvw=unit_lut_domain(raw,p.domainMin.xyz,p.domainMax.xyz);
        surface.write(half4(half3(sample_tetrahedral_fast(lut,uvw,p.lutSize)),pixel.a),id);
    }

    kernel void optical_horizontal(texture2d<float,access::read> input [[texture(0)]],
                                   texture2d<float,access::write> small [[texture(1)]],
                                   texture2d<float,access::write> large [[texture(2)]],
                                   constant float4 *tap [[buffer(0)]], constant int4 &p [[buffer(1)]],
                                   threadgroup half4 *tgRow [[threadgroup(0)]],
                                   uint2 tgid [[threadgroup_position_in_grid]],
                                   uint2 tid [[thread_position_in_threadgroup]]) {
        int w = int(input.get_width());
        int y = int(tgid.y) + p.x;
        int count = p.y;
        int halo = count - 1;
        int countSmall = p.w > 0 ? p.w : count;
        int tileCols = halo <= 64 ? (256 - 2 * halo) : 256;
        int tileX0 = int(tgid.x) * tileCols;
        int cols = min(tileCols, w - tileX0);
        if (cols <= 0) { return; }
        int span = cols + 2 * halo;
        if (halo <= 64) {
            if (int(tid.x) < span) {
                int sx = reflect_cell(tileX0 - halo + int(tid.x), w);
                tgRow[tid.x] = half4(input.read(uint2(sx, y)));
            }
        } else {
            for (int gx = int(tid.x); gx < span; gx += 256) {
                int sx = reflect_cell(tileX0 - halo + gx, w);
                tgRow[gx] = half4(input.read(uint2(sx, y)));
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (int(tid.x) >= cols) { return; }
        int center = int(tid.x) + halo;
        float3 v = float3(tgRow[center].rgb);
        float3 a = tap[0].rgb * v, b = tap[count].rgb * v;
        for (int i = 1; i < countSmall; i++) {
            float3 s = float3(tgRow[center - i].rgb) + float3(tgRow[center + i].rgb);
            a += s * tap[i].rgb;
            b += s * tap[count + i].rgb;
        }
        for (int i = countSmall; i < count; i++) {
            float3 s = float3(tgRow[center - i].rgb) + float3(tgRow[center + i].rgb);
            b += s * tap[count + i].rgb;
        }
        uint2 at = uint2(uint(tileX0 + int(tid.x)), uint(y % p.z));
        small.write(float4(half4(half3(a),1.h)),at); large.write(float4(half4(half3(b),1.h)),at);
    }
    kernel void optical_vertical(texture2d<float,access::read_write> surface [[texture(0)]],
                                 texture2d<float,access::read> small [[texture(1)]],
                                 texture2d<float,access::read> large [[texture(2)]],
                                 constant float4 *tap [[buffer(0)]], constant int4 &p [[buffer(1)]],
                                 constant float4 &mixing [[buffer(2)]],
                                 threadgroup half4 *tg [[threadgroup(0)]],
                                 uint2 tgid [[threadgroup_position_in_grid]],
                                 uint2 tid [[thread_position_in_threadgroup]]) {
        int w = int(surface.get_width()), h = int(surface.get_height());
        int count = p.y;
        int halo = count - 1;
        int rowsPerTG = p.w >> 16; // 0 = direct fallback, else 16/32/64
        int countSmall = p.w & 0xffff;
        if (countSmall == 0) { countSmall = count; }
        int haloS = countSmall - 1;
        int x = int(tgid.x) * 16 + int(tid.x);
        bool inX = x < w;
        int tileY0 = int(tgid.y) * (rowsPerTG > 0 ? rowsPerTG : 16) + p.x;
        int iters = rowsPerTG > 0 ? (rowsPerTG >> 4) : 1;
        float3 a[4], b[4];

        if (rowsPerTG > 0) {
            int spanS = rowsPerTG + 2 * haloS;
            for (int ly = int(tid.y); ly < spanS; ly += 16) {
                int sy = reflect_cell(tileY0 - haloS + ly, h) % p.z;
                tg[ly * 16 + int(tid.x)] = inX ? half4(small.read(uint2(x, sy))) : half4(0.h);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (inX) {
                for (int r = 0; r < iters; r++) {
                    int cy = int(tid.y) + r * 16 + haloS;
                    float3 acc = float3(tg[cy * 16 + int(tid.x)].rgb) * tap[0].rgb;
                    for (int i = 1; i < countSmall; i++) {
                        float3 s = float3(tg[(cy - i) * 16 + int(tid.x)].rgb) + float3(tg[(cy + i) * 16 + int(tid.x)].rgb);
                        acc += s * tap[i].rgb;
                    }
                    a[r] = acc;
                }
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);

            int spanL = rowsPerTG + 2 * halo;
            for (int ly = int(tid.y); ly < spanL; ly += 16) {
                int sy = reflect_cell(tileY0 - halo + ly, h) % p.z;
                tg[ly * 16 + int(tid.x)] = inX ? half4(large.read(uint2(x, sy))) : half4(0.h);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (inX) {
                for (int r = 0; r < iters; r++) {
                    int cy = int(tid.y) + r * 16 + halo;
                    float3 acc = float3(tg[cy * 16 + int(tid.x)].rgb) * tap[count].rgb;
                    for (int i = 1; i < count; i++) {
                        float3 s = float3(tg[(cy - i) * 16 + int(tid.x)].rgb) + float3(tg[(cy + i) * 16 + int(tid.x)].rgb);
                        acc += s * tap[count + i].rgb;
                    }
                    b[r] = acc;
                }
            }
        } else if (inX && tileY0 + int(tid.y) < h) {
            int y0 = tileY0 + int(tid.y);
            uint2 cAt = uint2(uint(x), uint(y0 % p.z));
            float3 a0 = small.read(cAt).rgb * tap[0].rgb;
            float3 b0 = large.read(cAt).rgb * tap[count].rgb;
            for (int i = 1; i < countSmall; i++) {
                uint2 uAt = uint2(uint(x), uint(reflect_cell(y0 - i, h) % p.z));
                uint2 dAt = uint2(uint(x), uint(reflect_cell(y0 + i, h) % p.z));
                a0 += (small.read(uAt).rgb + small.read(dAt).rgb) * tap[i].rgb;
                b0 += (large.read(uAt).rgb + large.read(dAt).rgb) * tap[count + i].rgb;
            }
            for (int i = countSmall; i < count; i++) {
                uint2 uAt = uint2(uint(x), uint(reflect_cell(y0 - i, h) % p.z));
                uint2 dAt = uint2(uint(x), uint(reflect_cell(y0 + i, h) % p.z));
                b0 += (large.read(uAt).rgb + large.read(dAt).rgb) * tap[count + i].rgb;
            }
            a[0] = a0; b[0] = b0;
        }

        if (!inX) { return; }
        for (int r = 0; r < iters; r++) {
            int y = tileY0 + int(tid.y) + r * 16;
            if (y >= h) { continue; }
            uint2 at = uint2(uint(x), uint(y));
            float4 orig = surface.read(at);
            float3 v = mix(a[r], b[r], mixing.rgb);
            if (mixing.w != 0.f) {
                float3 d = mixing.rgb * (a[r] - b[r]), bound = select(1.f - orig.rgb, orig.rgb, d < 0.f);
                v = orig.rgb + bound * tanh(clamp(d / max(bound, 1e-20f), -10.f, 10.f));
            }
            surface.write(float4(half4(half3(v),half(orig.a))),at);
        }
    }
    """
}

extension ShaderSource {
    static let layerBalance = """
    kernel void layer_balance(texture2d<float,access::read> raw [[texture(0)]],
                              texture2d<float,access::read_write> dye [[texture(1)]],
                              texture2d_array<float,access::sample> coverage [[texture(5)]],
                              texture2d<float,access::sample> k0 [[texture(6)]],texture2d<float,access::sample> k1 [[texture(7)]],
                              texture2d<float,access::sample> k2 [[texture(8)]],texture2d<float,access::sample> k3 [[texture(9)]],
                              constant LocalMaskParameters &m [[buffer(6)]],constant LocalMaskRefinement &r [[buffer(7)]],
                              uint2 id [[thread_position_in_grid]]) {
        float2 uv=(float2(id)+.5f)/float2(raw.get_width(),raw.get_height());
        float4 p=dye.read(id);
        p.rgb+=local_balance_at(raw.read(id).rgb,uv,coverage,m,r,k0,k1,k2,k3);
        dye.write(p,id);
    }
    """
}

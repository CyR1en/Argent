extension ShaderSource {
    /// The tone step's kernels (`PrintTone`), compiled after `lut3D`. Each is made from an untoned kernel's own text, so
    /// a change to one reaches the other, and the untoned kernels stay as they are: a print without a tone step
    /// keeps its bytes (`LightCompilerBaselineTests`).
    ///
    /// The Negative LUT pass has the frame's light, so it writes each pixel's local base, in stops against 0.18, to the
    /// density's alpha, and takes from the light going in the share of colour the table's `w` gives for that base. Under Dehaze
    /// that base is the untouched one taken through Dehaze's map (`presence_dehazed_base`), so the step reads the level of the light
    /// it acts on. The print pass looks up the offset for that base in the render's table (`PrintToneTable`), per
    /// channel, and adds it to the dye amounts, so it moves the print's exposure as print exposure does, and grain, keyed to
    /// the film's own amounts, is not moved.
    static let printTone: String = """

    // Where the table's first entry and its spacing sit, in stops against 0.18. It mirrors PrintToneTableInfo in Swift.
    struct PrintToneTableInfo {
        float start;
        float step;
        uint count;
        uint unused;
    };

    // A pixel's local base, from the same field and the same guide before Exposure as the manual tone controls read. Under Dehaze the
    // toned kernels then take it through Dehaze's map, and the manual tone controls keep it.
    static inline half print_tone_base(float4 pixel, float2 uv, texture2d<float, access::sample> base) {
        return half(tone_base_log2(manual_guide(float3(pixel.rgb)), uv, base) - log2(0.18f));
    }

    // The offset in dye amounts for the base the Negative LUT pass left in the alpha, between the table's entries.
    static inline float3 print_tone_amounts(half4 pixel, constant float4 *table, constant PrintToneTableInfo &info) {
        float position = clamp((float(pixel.a) - info.start) / info.step, 0.0f, float(info.count - 1));
        uint low = min(uint(position), info.count - 2);
        return mix(table[low].rgb, table[low + 1].rgb, position - float(low));
    }

    // A burn's share of the scene's colour taken away, keeping luminance, for the base the pixel has, between the table's
    // entries. It is for pale light: skies measure 0.17 to 0.34 of their luminance from brightest channel to darkest, and
    // flowers and coloured lights 1.3 to 2.3, so it is all gone by 1 and a burned flower or lamp keeps its colour.
    static inline float3 print_tone_colour(float3 scene, float baseStops, constant float4 *table, constant PrintToneTableInfo &info) {
        float position = clamp((baseStops - info.start) / info.step, 0.0f, float(info.count - 1));
        uint low = min(uint(position), info.count - 2);
        float share = mix(table[low].a, table[low + 1].a, position - float(low));
        float luminance = dot(scene, float3(0.2627f, 0.6780f, 0.0593f));
        float spread = max(max(scene.r, scene.g), scene.b) - min(min(scene.r, scene.g), scene.b);
        share *= 1.0f - smoothstep(0.5f, 1.0f, spread / max(luminance, 1e-4f));
        return mix(scene, float3(luminance), share);
    }

    """ + toned("apply_lut3d", edits: plainNegativeEdits)
        + toned("apply_lut3d_halation", edits: halationNegativeEdits)
        + toned("apply_print_lut", edits: printEdits + [("print_amounts(float3(pixel.rgb), float3(pixel.rgb),",
                                                        "print_amounts(float3(pixel.rgb) + print_tone_amounts(pixel, toneTable, toneInfo), float3(pixel.rgb),")])
        + toned("apply_print_lut_sharpened", edits: printEdits + [("print_amounts(float3(pixel.rgb) + detail, float3(pixel.rgb),",
                                                                  "print_amounts(float3(pixel.rgb) + detail + print_tone_amounts(pixel, toneTable, toneInfo), float3(pixel.rgb),")])
        + structuralPrint

    static let structuralPrint = """
    struct CloudBrick {
        int2 origin, fineOrigin, full, outputSize;
        int radius;
        uint seed;
        float amount;
        uint toned;
        float2 ratios;
        int2 grainOrigin;
        int2 fineLimit;
        int tileWidth;
        uint first, last;
        int radiusS, radiusL;
        int tileHeight;
        uint shiftM;
        int chunkW, chunkH;
    };

    // Reference-cell innovations depend only on the frame seed, band, record and absolute cell.
    static inline float3 cloud_innovation(int2 cell, uint seed) {
        uint h = grain_hash(as_type<uint>(cell.x) ^ grain_hash(as_type<uint>(cell.y) ^ seed));
        float3 z;
        for(uint c=0;c<3;c++) {
            uint a=grain_hash(h+0x9e3779b9u*c), b=grain_hash(a+0x85ebca6bu);
            z[c]=sqrt(-2.f*log(grain_uniform(a)))*cos(6.28318530718f*grain_uniform(b));
        }
        return z;
    }

    kernel void cloud_horizontal(texture2d<float,access::write> small [[texture(0)]],
                                 texture2d<float,access::write> large [[texture(1)]],
                                 constant CloudBrick &p [[buffer(0)]], device const float2 *tap [[buffer(1)]],
                                 uint2 id [[thread_position_in_grid]]) {
        int2 cell=p.fineOrigin+p.grainOrigin+int2(id)-int2(0,p.radius);
        float3 a(0),b(0);
        for(int i=-p.radius;i<=p.radius;i++) {
            float2 w=tap[abs(i)];
            a+=w.x*cloud_innovation(cell+int2(i,0),p.seed);
            b+=w.y*cloud_innovation(cell+int2(i,0),p.seed^0xc2b2ae35u);
        }
        small.write(float4(a,0),id); large.write(float4(b,0),id);
    }

    // log Gamma(k+1) via recurrence and Stirling, with positive arguments only.
    static inline float cloud_lgamma1(float k) {
        float t=k+1.f, correction=0.f;
        while(t<8.f) { correction-=log(t); t+=1.f; }
        float v=1.f/t, v2=v*v;
        return correction+(t-.5f)*log(t)-t+.918938533205f+v*(1.f/12.f+v2*(-1.f/360.f+v2/1260.f));
    }
    static inline float2 gamma_cdf_val_pref(float k, float m, float lg) {
        float x=exp(m);
        float pref=exp(k*m-x-lg);
        if(x<k+1.f) {
            float t=1.f,sum=t;
            for(int i=1;i<=96;i++) { t*=x/(k+i); sum+=t; if(t<sum*2e-7f) break; }
            return float2(pref*sum, pref);
        }
        float b=x+1.f-k, c=1e25f, d=1.f/b, h=d;
        for(int i=1;i<=64;i++) {
            float an=float(i)*(k-i); b+=2.f;
            d=1.f/(an*d+b); c=b+an/c;
            float f=d*c; h*=f; if(abs(f-1.f)<3e-7f) break;
        }
        return float2(1.f-k*pref*h, pref);
    }
    static inline float cloud_positive(float a,float sigma,float z) {
        if(a<=0.f || sigma<=0.f) return max(a,0.f);
        float cv=sigma/a, k=1.f/(cv*cv);
        float w=max(0.f,1.f-cv*cv/9.f+cv*z/3.f);
        float wh=a*w*w*w;
        if(k>=32.f) return wh;
        float t=1.f/(1.f+.2316419f*abs(z));
        float tail=.3989422804f*exp(-.5f*z*z)*t*(.31938153f+t*(-.356563782f+t*(1.781477937f+t*(-1.821255978f+t*1.330274429f))));
        float u=clamp(z<0.f ? tail : 1.f-tail,1e-8f,1.f-1e-7f);
        float lg=cloud_lgamma1(k);
        float lo=min(-80.f,(log(u)+lg)/k-1.f), hi=log(k+14.f*sqrt(k)+24.f);
        if(hi<=lo) return 0.f;
        lo=max(lo,-88.f);
        float m;
        if(k>=0.5f && w>0.1f) {
            m=log(k)+3.f*log(w);
        } else if(u<0.5f) {
            m=(log(u)+lg)/k;
        } else {
            float q=max(1e-7f,1.f-u);
            float e=-log(q);
            m=log(max(1e-12f,e+(k-1.f)*log(max(1.f,e))));
        }
        m=clamp(m,lo+1e-4f,hi-1e-4f);
        for(int i=0;i<24;i++) {
            float2 vp=gamma_cdf_val_pref(k,m,lg);
            float err=vp.x-u;
            if(err<0.f) lo=m; else hi=m;
            if(hi-lo<2e-6f) { m=.5f*(lo+hi); break; }
            float d1=k*vp.y;
            float next=.5f*(lo+hi);
            if(d1>1e-20f) {
                float dm=-err/d1;
                float cand=m+dm;
                if(cand>lo && cand<hi) {
                    next=cand;
                    if(abs(dm)<2e-6f) { m=cand; break; }
                }
            }
            m=next;
        }
        float exact=a*(exp(m)/k);
        return mix(exact,wh,smoothstep(24.f,32.f,k));
    }

    kernel void cloud_gamma_lut(texture2d<float,access::write> out [[texture(0)]],
                                uint2 id [[thread_position_in_grid]]) {
        if(id.x>=out.get_width() || id.y>=out.get_height()) return;
        float z=-5.5f+11.f*float(id.x)/255.f;
        float k=exp2(-2.f+7.f*float(id.y)/127.f);
        float q=cloud_positive(1.f,rsqrt(k),z);
        out.write(float4(powr(max(q,0.f),1.f/3.f),0.f,0.f,0.f),id);
    }

    static float __attribute__((noinline)) cloud_positive_slow(float a, float sigma, float z) {
        return cloud_positive(a, sigma, z);
    }

    struct CloudGammaPrep {
        float3 aEff;
        float3 c0;
        float3 c1;
        float3 vCoord;
        float3 sigmaRms;
        uint mode;
    };

    static inline CloudGammaPrep cloud_prep_gamma(float3 pixel, float3 sigmaRms) {
        CloudGammaPrep g;
        g.aEff = max(pixel, float3(0.f));
        g.sigmaRms = sigmaRms;
        g.c0 = float3(1.f);
        g.c1 = float3(0.f);
        g.vCoord = float3(0.5f);
        g.mode = 0u;
        for (uint c = 0u; c < 3u; c++) {
            float a = pixel[c], sr = sigmaRms[c];
            if (a > 0.f && sr > 0.f) {
                float cv = sr / a;
                float invK = cv * cv;
                if (invK <= (1.f / 32.f)) {
                    g.c0[c] = 1.f - invK * (1.f / 9.f);
                    g.c1[c] = cv * (1.f / 3.f);
                } else if (invK <= 4.f) {
                    g.vCoord[c] = fma(-log2(invK), 127.f / (7.f * 128.f), (2.f * 127.f / 7.f + 0.5f) / 128.f);
                    g.mode |= (1u << (2u * c));
                } else {
                    g.mode |= (2u << (2u * c));
                }
            }
        }
        return g;
    }

    static inline float3 cloud_positive_eval(CloudGammaPrep g, float3 z, texture2d<float, access::sample> qlut) {
        if (g.mode == 0u) {
            float3 w = max(float3(0.f), fma(g.c1, z, g.c0));
            return g.aEff * (w * w * w);
        }
        constexpr sampler qs(filter::linear, address::clamp_to_edge, coord::normalized);
        float3 amount;
        for (uint c = 0u; c < 3u; c++) {
            uint m = (g.mode >> (2u * c)) & 3u;
            if (m == 0u) {
                float w = max(0.f, fma(g.c1[c], z[c], g.c0[c]));
                amount[c] = g.aEff[c] * (w * w * w);
            } else if (m == 1u && abs(z[c]) <= 5.5f) {
                float u = fma(z[c], 255.f / (11.f * 256.f), 0.5f);
                float q = qlut.sample(qs, float2(u, g.vCoord[c])).r;
                amount[c] = g.aEff[c] * (q * q * q);
            } else {
                amount[c] = cloud_positive_slow(g.aEff[c], g.sigmaRms[c], z[c]);
            }
        }
        return amount;
    }

    static inline float cloud_blurred_luma(texture2d<float,access::read> dye, int2 id, int radius,
                                           float3 luma, constant float *weights) {
        int2 last=int2(dye.get_width()-1,dye.get_height()-1);
        float sum=0.f;
        for (int y=-radius; y<=radius; y++) {
            float row=0.f;
            for (int x=-radius; x<=radius; x++) {
                uint2 p=uint2(clamp(id+int2(x,y),int2(0),last));
                row+=weights[x+radius]*dot(luma,dye.read(p).rgb);
            }
            sum+=weights[y+radius]*row;
        }
        return sum;
    }

    kernel void cloud_print(texture2d<float,access::read> dye [[texture(0)]],
                            texture2d<float,access::write> out [[texture(1)]],
                            texture3d<half,access::read> lut [[texture(2)]],
                            texture2d<float,access::read> small [[texture(3)]],
                            texture2d<float,access::read> large [[texture(4)]],
                            texture2d<float,access::read> curves [[texture(5)]],
                            constant CloudBrick &p [[buffer(0)]], device const float2 *tap [[buffer(1)]],
                            device const float4 *grain [[buffer(2)]], constant PrintParams &print [[buffer(3)]],
                            constant ManualCurveParameters &manual [[buffer(4)]], constant ToneCurveParameters &cp [[buffer(5)]],
                            constant PresencePrintParameters &presence [[buffer(6)]], constant float4 *tone [[buffer(7)]],
                            constant PrintToneTableInfo &info [[buffer(8)]], device float4 *partial [[buffer(9)]],
                            constant float *sharpWeights [[buffer(10)]], uint2 gid [[thread_position_in_grid]]) {
        int2 id=p.origin+int2(gid);
        float4 pixel=dye.read(uint2(id));
        float3 offset=float3(print.offsetR,print.offsetG,print.offsetB);
        if (print.sharpenRadius || print.scalingRadius) {
            float3 luma=float3(print.lumaR,print.lumaG,print.lumaB);
            float center=dot(pixel.rgb,luma);
            int r=int(print.sharpenRadius);
            float sensor=cloud_blurred_luma(dye,id,r,luma,sharpWeights);
            float scaling=cloud_blurred_luma(dye,id,int(print.scalingRadius),luma,sharpWeights+2*r+1);
            float detail=print.sharpenAmount*(center-sensor)+print.scalingAmount*(center-scaling);
            float squared=detail*detail;
            offset+=detail*squared/max(squared+print.sharpenThreshold*print.sharpenThreshold,1e-20f);
        }
        if(p.toned) offset+=print_tone_amounts(half4(pixel),tone,info);
        float3 sigma, share;
        for(int c=0;c<3;c++) {
            float x=saturate(pixel[c])*255.f; int i=min(int(x),254);
            sigma[c]=mix(grain[i][c],grain[i+1][c],x-i)*p.amount;
            share[c]=mix(grain[i].w,grain[i+1].w,x-i);
        }
        float3 f=sqrt(share)*p.ratios.x, g=sqrt(1.f-share)*p.ratios.y;
        float3 rms=sqrt(f*f+g*g);
        long2 l=long2(id)*long2(p.full),r=l+long2(p.full),outSz=long2(p.outputSize);
        int2 lo=int2(l/outSz),hi=int2((r+outSz-1)/outSz);
        lo=max(lo,p.fineOrigin); hi=min(hi,p.fineLimit);
        uint index=gid.y*p.tileWidth+gid.x;
        float3 rgb=p.first ? float3(0.f) : partial[index].rgb;
        for(int y=lo.y;y<hi.y;y++) for(int x=lo.x;x<hi.x;x++) {
            int2 cell(x,y),at=cell-p.fineOrigin+int2(0,p.radius);
            float3 za(0),zb(0);
            for(int i=-p.radius;i<=p.radius;i++) {
                float2 w=tap[abs(i)]; uint2 loc=uint2(at+int2(0,i));
                za+=w.x*small.read(loc).rgb; zb+=w.y*large.read(loc).rgb;
            }
            float3 z=(f*za+g*zb)/max(rms,1e-12f), amount;
            for(int c=0;c<3;c++) amount[c]=cloud_positive(pixel[c],sigma[c]*rms[c],z[c]);
            float3 d=saturate(amount+offset);
            float3 light=paper_light_fast(unit_lut_domain(d,print.domainMin.xyz,print.domainMax.xyz),lut,print);
            long2 overlap=min((long2(cell)+1)*outSz,r)-max(long2(cell)*outSz,l);
            float2 weight=float2(overlap)/float2(p.full);
            rgb+=light*(weight.x*weight.y);
        }
        if (!p.last) { partial[index]=float4(rgb,0.f); return; }
        half3 stored=print_storage(tone_curves(manual_print(presence_print(rgb,presence),manual),curves,cp),cp);
        out.write(float4(float3(stored),p.toned ? 1.f : pixel.a),uint2(id));
    }

    kernel void cloud_print_native(texture2d<float,access::read> dye [[texture(0)]],
                                   texture2d<float,access::write> out [[texture(1)]],
                                   texture3d<half,access::read> lut [[texture(2)]],
                                   texture2d<float,access::read> curves [[texture(3)]],
                                   texture2d<float,access::sample> qlut [[texture(4)]],
                                   constant CloudBrick &p [[buffer(0)]], device const float2 *tap [[buffer(1)]],
                                   device const float4 *grain [[buffer(2)]], constant PrintParams &print [[buffer(3)]],
                                   constant ManualCurveParameters &manual [[buffer(4)]], constant ToneCurveParameters &cp [[buffer(5)]],
                                   constant PresencePrintParameters &presence [[buffer(6)]], constant float4 *tone [[buffer(7)]],
                                   constant PrintToneTableInfo &info [[buffer(8)]], constant float *sharpWeights [[buffer(9)]],
                                   threadgroup half *tg [[threadgroup(0)]],
                                   uint2 tgid [[threadgroup_position_in_grid]], uint2 tid [[thread_position_in_threadgroup]]) {
        // 32x16 output tile with 32x8 = 256 threads (each thread handles 2 rows: tid.y and tid.y + 8).
        uint linear = tid.y * 32u + tid.x;
        int2 tileOrigin = int2(int(tgid.x) * 32, int(tgid.y) * 16);

        // Phase 1: Capture sharpening first into 2 scalar registers, then reuse all TG memory for grain.
        float sharpDetail[2] = { 0.f, 0.f };
        int r1 = int(print.sharpenRadius), r2 = int(print.scalingRadius);
        int sr = max(r1, r2);
        if (sr > 0 && sr <= 6) {
            float3 luma = float3(print.lumaR, print.lumaG, print.lumaB);
            int lumaW = 32 + 2 * sr;
            int lumaH = 16 + 2 * sr;
            int totalLuma = lumaW * lumaH;
            threadgroup float *tgLuma = (threadgroup float *)tg;
            threadgroup float *tgHBlur = tgLuma + ((totalLuma + 3) & ~3);
            int2 last = int2(dye.get_width() - 1, dye.get_height() - 1);
            for (int idx = int(linear); idx < totalLuma; idx += 256) {
                int ly = idx / lumaW;
                int lx = idx - ly * lumaW;
                uint2 loc = uint2(clamp(tileOrigin + int2(lx - sr, ly - sr), int2(0), last));
                tgLuma[idx] = dot(luma, dye.read(loc).rgb);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            float center[2] = {
                tgLuma[(int(tid.y) + sr) * lumaW + (int(tid.x) + sr)],
                tgLuma[(int(tid.y) + 8 + sr) * lumaW + (int(tid.x) + sr)]
            };
            float sensor[2] = { center[0], center[1] };
            if (r1 > 0) {
                int hRows = 16 + 2 * r1;
                for (int idx = int(linear); idx < hRows * 32; idx += 256) {
                    int hy = idx >> 5;
                    int hx = idx & 31;
                    int srcY = hy + (sr - r1);
                    float s = 0.f;
                    int rowBase = srcY * lumaW + hx + sr;
                    for (int x = -r1; x <= r1; x++) { s += sharpWeights[x + r1] * tgLuma[rowBase + x]; }
                    tgHBlur[idx] = s;
                }
                threadgroup_barrier(mem_flags::mem_threadgroup);
                for (int pIdx = 0; pIdx < 2; pIdx++) {
                    float s = 0.f;
                    int row0 = int(tid.y) + pIdx * 8 + r1;
                    for (int y = -r1; y <= r1; y++) { s += sharpWeights[y + r1] * tgHBlur[(row0 + y) * 32 + int(tid.x)]; }
                    sensor[pIdx] = s;
                }
            }
            float scaling[2] = { center[0], center[1] };
            if (r2 > 0) {
                threadgroup_barrier(mem_flags::mem_threadgroup);
                constant float *sw2 = sharpWeights + 2 * r1 + 1;
                int hRows = 16 + 2 * r2;
                for (int idx = int(linear); idx < hRows * 32; idx += 256) {
                    int hy = idx >> 5;
                    int hx = idx & 31;
                    int srcY = hy + (sr - r2);
                    float s = 0.f;
                    int rowBase = srcY * lumaW + hx + sr;
                    for (int x = -r2; x <= r2; x++) { s += sw2[x + r2] * tgLuma[rowBase + x]; }
                    tgHBlur[idx] = s;
                }
                threadgroup_barrier(mem_flags::mem_threadgroup);
                for (int pIdx = 0; pIdx < 2; pIdx++) {
                    float s = 0.f;
                    int row0 = int(tid.y) + pIdx * 8 + r2;
                    for (int y = -r2; y <= r2; y++) { s += sw2[y + r2] * tgHBlur[(row0 + y) * 32 + int(tid.x)]; }
                    scaling[pIdx] = s;
                }
            }
            float thresh2 = print.sharpenThreshold * print.sharpenThreshold;
            for (int pIdx = 0; pIdx < 2; pIdx++) {
                float detail = print.sharpenAmount * (center[pIdx] - sensor[pIdx])
                             + print.scalingAmount * (center[pIdx] - scaling[pIdx]);
                float squared = detail * detail;
                sharpDetail[pIdx] = detail * squared / max(squared + thresh2, 1e-20f);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }

        // Phase 2 & 3: Compute small band then large band sequentially into the SAME compact TG buffer.
        float3 za[2] = { float3(0.f), float3(0.f) };
        float3 zb[2] = { float3(0.f), float3(0.f) };
        int baseX = tileOrigin.x + p.grainOrigin.x;
        int baseY0 = tileOrigin.y + p.grainOrigin.y;

        for (int band = 0; band < 2; band++) {
            int r = band == 0 ? p.radiusS : p.radiusL;
            uint bandSeed = band == 0 ? p.seed : (p.seed ^ 0xc2b2ae35u);
            int rows = 16 + 2 * r;
            int innovW = 32 + 2 * r;
            int batchRows = max(1, 256 / innovW);
            int horizHalfs = ((rows * 32 * 3) + 7) & ~7;
            threadgroup half *tgHoriz = tg;
            threadgroup float *tgInnov = (threadgroup float *)(tg + horizHalfs);
            int baseY = baseY0 - r;
            for (int r0 = 0; r0 < rows; r0 += batchRows) {
                int rc = min(batchRows, rows - r0);
                int totalInnov = rc * innovW;
                if (int(linear) < totalInnov) {
                    int dr = int(linear) / innovW;
                    int dx = int(linear) - dr * innovW;
                    float3 inv = cloud_innovation(int2(baseX + dx - r, baseY + r0 + dr), bandSeed);
                    int iBase = (dr * innovW + dx) * 3;
                    tgInnov[iBase + 0] = inv.x;
                    tgInnov[iBase + 1] = inv.y;
                    tgInnov[iBase + 2] = inv.z;
                }
                threadgroup_barrier(mem_flags::mem_threadgroup);
                int totalOut = rc * 32;
                for (int idx = int(linear); idx < totalOut; idx += 256) {
                    int dr = idx >> 5;
                    int col = idx & 31;
                    int center = dr * innovW + col + r;
                    float w0 = band == 0 ? tap[0].x : tap[0].y;
                    int cBase = center * 3;
                    float3 acc = w0 * float3(tgInnov[cBase], tgInnov[cBase + 1], tgInnov[cBase + 2]);
                    for (int i = 1; i <= r; i++) {
                        float wi = band == 0 ? tap[i].x : tap[i].y;
                        int lBase = (center - i) * 3, rBase = (center + i) * 3;
                        float3 s = float3(tgInnov[lBase] + tgInnov[rBase],
                                          tgInnov[lBase + 1] + tgInnov[rBase + 1],
                                          tgInnov[lBase + 2] + tgInnov[rBase + 2]);
                        acc += wi * s;
                    }
                    int outBase = ((r0 + dr) * 32 + col) * 3;
                    tgHoriz[outBase + 0] = half(acc.x);
                    tgHoriz[outBase + 1] = half(acc.y);
                    tgHoriz[outBase + 2] = half(acc.z);
                }
                threadgroup_barrier(mem_flags::mem_threadgroup);
            }
            for (int pIdx = 0; pIdx < 2; pIdx++) {
                int row0 = int(tid.y) + pIdx * 8 + r;
                float w0 = band == 0 ? tap[0].x : tap[0].y;
                int cBase = (row0 * 32 + int(tid.x)) * 3;
                float3 acc = w0 * float3(float(tgHoriz[cBase]), float(tgHoriz[cBase + 1]), float(tgHoriz[cBase + 2]));
                for (int i = 1; i <= r; i++) {
                    float wi = band == 0 ? tap[i].x : tap[i].y;
                    int uBase = ((row0 - i) * 32 + int(tid.x)) * 3;
                    int dBase = ((row0 + i) * 32 + int(tid.x)) * 3;
                    float3 s = float3(float(tgHoriz[uBase]) + float(tgHoriz[dBase]),
                                      float(tgHoriz[uBase + 1]) + float(tgHoriz[dBase + 1]),
                                      float(tgHoriz[uBase + 2]) + float(tgHoriz[dBase + 2]));
                    acc += wi * s;
                }
                if (band == 0) { za[pIdx] = acc; } else { zb[pIdx] = acc; }
            }
            if (band == 0) { threadgroup_barrier(mem_flags::mem_threadgroup); }
        }

        // Phase 4: Evaluate paper print & finish for both pixels owned by this thread.
        int x = tileOrigin.x + int(tid.x);
        if (x >= p.outputSize.x) { return; }
        float3 baseOffset = float3(print.offsetR, print.offsetG, print.offsetB);
        for (int pIdx = 0; pIdx < 2; pIdx++) {
            int y = tileOrigin.y + int(tid.y) + pIdx * 8;
            if (y >= p.outputSize.y) { continue; }
            int2 id = int2(x, y);
            float4 pixel = dye.read(uint2(id));
            float3 offset = baseOffset + sharpDetail[pIdx];
            if (sr > 6) {
                float3 luma = float3(print.lumaR, print.lumaG, print.lumaB);
                float center = dot(pixel.rgb, luma);
                float sensor = r1 > 0 ? cloud_blurred_luma(dye, id, r1, luma, sharpWeights) : center;
                float scaling = r2 > 0 ? cloud_blurred_luma(dye, id, r2, luma, sharpWeights + 2 * r1 + 1) : center;
                float detail = print.sharpenAmount * (center - sensor) + print.scalingAmount * (center - scaling);
                float squared = detail * detail;
                offset += detail * squared / max(squared + print.sharpenThreshold * print.sharpenThreshold, 1e-20f);
            }
            if (p.toned) { offset += print_tone_amounts(half4(pixel), tone, info); }

            float3 sigma, share;
            for (int c = 0; c < 3; c++) {
                float vx = saturate(pixel[c]) * 255.f;
                int i = min(int(vx), 254);
                float frac = vx - float(i);
                sigma[c] = mix(grain[i][c], grain[i + 1][c], frac) * p.amount;
                share[c] = mix(grain[i].w, grain[i + 1].w, frac);
            }
            float3 f = sqrt(share) * p.ratios.x, g = sqrt(1.f - share) * p.ratios.y;
            float3 rms = sqrt(f * f + g * g);
            float3 invRms = 1.f / max(rms, 1e-12f);
            float3 z = (f * za[pIdx] + g * zb[pIdx]) * invRms;
            CloudGammaPrep gp = cloud_prep_gamma(pixel.rgb, sigma * rms);
            float3 amount = cloud_positive_eval(gp, z, qlut);
            float3 d = saturate(amount + offset);
            float3 rgb = paper_light_fast(unit_lut_domain(d, print.domainMin.xyz, print.domainMax.xyz), lut, print);
            half3 stored = print_storage(tone_curves(manual_print(presence_print(rgb, presence), manual), curves, cp), cp);
            out.write(float4(float3(stored), p.toned ? 1.f : pixel.a), uint2(id));
        }
    }

    kernel void cloud_print_reduced(texture2d<float,access::read> dye [[texture(0)]],
                                    texture2d<float,access::write> out [[texture(1)]],
                                    texture3d<half,access::read> lut [[texture(2)]],
                                    texture2d<float,access::read> curves [[texture(3)]],
                                    texture2d<float,access::sample> qlut [[texture(4)]],
                                    constant CloudBrick &p [[buffer(0)]], device const float2 *tap [[buffer(1)]],
                                    device const float4 *grain [[buffer(2)]], constant PrintParams &print [[buffer(3)]],
                                    constant ManualCurveParameters &manual [[buffer(4)]], constant ToneCurveParameters &cp [[buffer(5)]],
                                    constant PresencePrintParameters &presence [[buffer(6)]], constant float4 *tone [[buffer(7)]],
                                    constant PrintToneTableInfo &info [[buffer(8)]], constant float *sharpWeights [[buffer(9)]],
                                    threadgroup half *tg [[threadgroup(0)]],
                                    uint2 tgid [[threadgroup_position_in_grid]],
                                    uint linear [[thread_index_in_threadgroup]],
                                    uint simdId [[simdgroup_index_in_threadgroup]],
                                    uint laneId [[thread_index_in_simdgroup]],
                                    uint simdCount [[simdgroups_per_threadgroup]]) {
        int ow = p.tileWidth, oh = p.tileHeight;
        int2 tileOrigin = int2(int(tgid.x) * ow, int(tgid.y) * oh);
        int2 tileEnd = min(tileOrigin + int2(ow, oh), p.outputSize);
        int countX = tileEnd.x - tileOrigin.x;
        int countY = tileEnd.y - tileOrigin.y;
        uint shiftM = p.shiftM;
        uint M = 1u << shiftM;
        uint pixIdx = linear >> shiftM;
        uint subIdx = linear & (M - 1u);
        int localX = int(pixIdx) % ow;
        int localY = int(pixIdx) / ow;
        int2 myId = tileOrigin + int2(localX, localY);
        bool validPix = (localX < countX && localY < countY);

        // Phase 1: Cooperative separable sharpening into register (only if sr > 0 && sr <= 6).
        float sharpenDetail = 0.f;
        int r1 = int(print.sharpenRadius), r2 = int(print.scalingRadius);
        int sr = max(r1, r2);
        if (sr > 0 && sr <= 6) {
            float3 luma = float3(print.lumaR, print.lumaG, print.lumaB);
            int lumaW = ow + 2 * sr;
            int lumaH = oh + 2 * sr;
            int totalLuma = lumaW * lumaH;
            threadgroup float *tgLuma = (threadgroup float *)tg;
            threadgroup float *tgHBlur = tgLuma + ((totalLuma + 3) & ~3);
            int2 last = int2(dye.get_width() - 1, dye.get_height() - 1);
            for (int idx = int(linear); idx < totalLuma; idx += 256) {
                int ly = idx / lumaW;
                int lx = idx - ly * lumaW;
                uint2 loc = uint2(clamp(tileOrigin + int2(lx - sr, ly - sr), int2(0), last));
                tgLuma[idx] = dot(luma, dye.read(loc).rgb);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            bool needSharp = validPix && (subIdx == 0u || M > 32u);
            float center = needSharp ? tgLuma[(localY + sr) * lumaW + (localX + sr)] : 0.f;
            float sensor = center;
            if (r1 > 0) {
                int hRows = oh + 2 * r1;
                int totalH = hRows * ow;
                for (int idx = int(linear); idx < totalH; idx += 256) {
                    int hy = idx / ow;
                    int hx = idx - hy * ow;
                    int srcY = hy + (sr - r1);
                    float s = 0.f;
                    int rowBase = srcY * lumaW + hx + sr;
                    for (int x = -r1; x <= r1; x++) { s += sharpWeights[x + r1] * tgLuma[rowBase + x]; }
                    tgHBlur[idx] = s;
                }
                threadgroup_barrier(mem_flags::mem_threadgroup);
                if (needSharp) {
                    sensor = 0.f;
                    int row0 = localY + r1;
                    for (int y = -r1; y <= r1; y++) { sensor += sharpWeights[y + r1] * tgHBlur[(row0 + y) * ow + localX]; }
                }
            }
            float scaling = center;
            if (r2 > 0) {
                threadgroup_barrier(mem_flags::mem_threadgroup);
                constant float *sw2 = sharpWeights + 2 * r1 + 1;
                int hRows = oh + 2 * r2;
                int totalH = hRows * ow;
                for (int idx = int(linear); idx < totalH; idx += 256) {
                    int hy = idx / ow;
                    int hx = idx - hy * ow;
                    int srcY = hy + (sr - r2);
                    float s = 0.f;
                    int rowBase = srcY * lumaW + hx + sr;
                    for (int x = -r2; x <= r2; x++) { s += sw2[x + r2] * tgLuma[rowBase + x]; }
                    tgHBlur[idx] = s;
                }
                threadgroup_barrier(mem_flags::mem_threadgroup);
                if (needSharp) {
                    scaling = 0.f;
                    int row0 = localY + r2;
                    for (int y = -r2; y <= r2; y++) { scaling += sw2[y + r2] * tgHBlur[(row0 + y) * ow + localX]; }
                }
            }
            if (needSharp) {
                float detail = print.sharpenAmount * (center - sensor) + print.scalingAmount * (center - scaling);
                float squared = detail * detail;
                sharpenDetail = detail * squared / max(squared + print.sharpenThreshold * print.sharpenThreshold, 1e-20f);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }

        // Phase 2: Per-output-pixel preparation in registers, broadcast across M partner lanes in 1 SIMD step.
        float4 pixel(0.f);
        float3 offset(0.f);
        float3 fEff(0.f), gEff(0.f);
        CloudGammaPrep gp;
        gp.aEff = float3(0.f); gp.c0 = float3(1.f); gp.c1 = float3(0.f);
        gp.vCoord = float3(0.5f); gp.sigmaRms = float3(0.f); gp.mode = 0u;

        if (validPix && (subIdx == 0u || M > 32u)) {
            pixel = dye.read(uint2(myId));
            offset = float3(print.offsetR, print.offsetG, print.offsetB) + sharpenDetail;
            if (sr > 6) {
                float3 luma = float3(print.lumaR, print.lumaG, print.lumaB);
                float center = dot(pixel.rgb, luma);
                float sensor = r1 > 0 ? cloud_blurred_luma(dye, myId, r1, luma, sharpWeights) : center;
                float scaling = r2 > 0 ? cloud_blurred_luma(dye, myId, r2, luma, sharpWeights + 2 * r1 + 1) : center;
                float detail = print.sharpenAmount * (center - sensor) + print.scalingAmount * (center - scaling);
                float squared = detail * detail;
                offset += detail * squared / max(squared + print.sharpenThreshold * print.sharpenThreshold, 1e-20f);
            }
            if (p.toned) { offset += print_tone_amounts(half4(pixel), tone, info); }
            float3 sigma, share;
            for (int c = 0; c < 3; c++) {
                float vx = saturate(pixel[c]) * 255.f;
                int i = min(int(vx), 254);
                float frac = vx - float(i);
                sigma[c] = mix(grain[i][c], grain[i + 1][c], frac) * p.amount;
                share[c] = mix(grain[i].w, grain[i + 1].w, frac);
            }
            float3 f = sqrt(share) * p.ratios.x, g = sqrt(1.f - share) * p.ratios.y;
            float3 rms = sqrt(f * f + g * g);
            float3 invRms = 1.f / max(rms, 1e-12f);
            fEff = f * invRms;
            gEff = g * invRms;
            gp = cloud_prep_gamma(pixel.rgb, sigma * rms);
        }
        if (M > 1u && M <= 32u) {
            uint srcLane = laneId & ~(M - 1u);
            offset = simd_shuffle(offset, srcLane);
            fEff = simd_shuffle(fEff, srcLane);
            gEff = simd_shuffle(gEff, srcLane);
            gp.aEff = simd_shuffle(gp.aEff, srcLane);
            gp.c0 = simd_shuffle(gp.c0, srcLane);
            gp.c1 = simd_shuffle(gp.c1, srcLane);
            gp.vCoord = simd_shuffle(gp.vCoord, srcLane);
            gp.sigmaRms = simd_shuffle(gp.sigmaRms, srcLane);
            gp.mode = simd_shuffle(gp.mode, srcLane);
        }

        long2 outSz = long2(p.outputSize), fullSz = long2(p.full);
        long2 myL = long2(myId) * fullSz, myR = myL + fullSz;
        int2 myLo = int2(myL / outSz), myHi = int2((myR + outSz - 1) / outSz);
        int2 fineMin = int2((long2(tileOrigin) * fullSz) / outSz);
        int2 fineMax = int2((long2(tileEnd) * fullSz + outSz - 1) / outSz);
        float2 invFull = 1.f / float2(p.full);
        float3 rgb(0.f);

        int maxCW = p.chunkW, maxCH = p.chunkH;
        for (int fy0 = fineMin.y; fy0 < fineMax.y; fy0 += maxCH) {
            int cH = min(maxCH, fineMax.y - fy0);
            for (int fx0 = fineMin.x; fx0 < fineMax.x; fx0 += maxCW) {
                int cW = min(maxCW, fineMax.x - fx0);
                int fineCount = cW * cH;
                int zaHalfs = (fineCount * 3 + 7) & ~7;
                threadgroup half *tgZa = tg;
                threadgroup half *tgZb = tg + zaHalfs;
                threadgroup half *tgHoriz = tgZb + zaHalfs;

                // Compute Band S into tgZa, then Band L into tgZb, reusing tgHoriz + tgInnov.
                int baseX = fx0 + p.grainOrigin.x;
                int baseY0 = fy0 + p.grainOrigin.y;
                for (int band = 0; band < 2; band++) {
                    int r = band == 0 ? p.radiusS : p.radiusL;
                    uint bandSeed = band == 0 ? p.seed : (p.seed ^ 0xc2b2ae35u);
                    int rows = cH + 2 * r;
                    int innovW = cW + 2 * r;
                    int batchRows = max(1, 256 / innovW);
                    int horizHalfs = ((rows * cW * 3) + 7) & ~7;
                    threadgroup half *tgInnov = tgHoriz + horizHalfs;
                    int baseY = baseY0 - r;

                    for (int r0 = 0; r0 < rows; r0 += batchRows) {
                        int rc = min(batchRows, rows - r0);
                        int totalInnov = rc * innovW;
                        if (int(linear) < totalInnov) {
                            int dr = int(linear) / innovW;
                            int dx = int(linear) - dr * innovW;
                            float3 inv = cloud_innovation(int2(baseX + dx - r, baseY + r0 + dr), bandSeed);
                            int iBase = (dr * innovW + dx) * 3;
                            tgInnov[iBase + 0] = half(inv.x);
                            tgInnov[iBase + 1] = half(inv.y);
                            tgInnov[iBase + 2] = half(inv.z);
                        }
                        threadgroup_barrier(mem_flags::mem_threadgroup);
                        int totalOut = rc * cW;
                        for (int idx = int(linear); idx < totalOut; idx += 256) {
                            int dr = idx / cW;
                            int col = idx - dr * cW;
                            int center = dr * innovW + col + r;
                            float w0 = band == 0 ? tap[0].x : tap[0].y;
                            int cBase = center * 3;
                            float3 acc = w0 * float3(float(tgInnov[cBase]), float(tgInnov[cBase + 1]), float(tgInnov[cBase + 2]));
                            for (int i = 1; i <= r; i++) {
                                float wi = band == 0 ? tap[i].x : tap[i].y;
                                int lBase = (center - i) * 3, rBase = (center + i) * 3;
                                float3 s = float3(float(tgInnov[lBase]) + float(tgInnov[rBase]),
                                                  float(tgInnov[lBase + 1]) + float(tgInnov[rBase + 1]),
                                                  float(tgInnov[lBase + 2]) + float(tgInnov[rBase + 2]));
                                acc += wi * s;
                            }
                            int outBase = ((r0 + dr) * cW + col) * 3;
                            tgHoriz[outBase + 0] = half(acc.x);
                            tgHoriz[outBase + 1] = half(acc.y);
                            tgHoriz[outBase + 2] = half(acc.z);
                        }
                        threadgroup_barrier(mem_flags::mem_threadgroup);
                    }

                    threadgroup half *tgDst = band == 0 ? tgZa : tgZb;
                    for (int idx = int(linear); idx < fineCount; idx += 256) {
                        int cy = idx / cW;
                        int cx = idx - cy * cW;
                        int row0 = cy + r;
                        float w0 = band == 0 ? tap[0].x : tap[0].y;
                        int cBase = (row0 * cW + cx) * 3;
                        float3 acc = w0 * float3(float(tgHoriz[cBase]), float(tgHoriz[cBase + 1]), float(tgHoriz[cBase + 2]));
                        for (int i = 1; i <= r; i++) {
                            float wi = band == 0 ? tap[i].x : tap[i].y;
                            int uBase = ((row0 - i) * cW + cx) * 3;
                            int dBase = ((row0 + i) * cW + cx) * 3;
                            float3 s = float3(float(tgHoriz[uBase]) + float(tgHoriz[dBase]),
                                              float(tgHoriz[uBase + 1]) + float(tgHoriz[dBase + 1]),
                                              float(tgHoriz[uBase + 2]) + float(tgHoriz[dBase + 2]));
                            acc += wi * s;
                        }
                        int dstBase = idx * 3;
                        tgDst[dstBase + 0] = half(acc.x);
                        tgDst[dstBase + 1] = half(acc.y);
                        tgDst[dstBase + 2] = half(acc.z);
                    }
                    threadgroup_barrier(mem_flags::mem_threadgroup);
                }

                // Print and accumulate owning fine cells in this chunk (zero atomics, zero duplicate blur!).
                if (validPix) {
                    int loX = max(myLo.x, fx0), hiX = min(myHi.x, fx0 + cW);
                    int loY = max(myLo.y, fy0), hiY = min(myHi.y, fy0 + cH);
                    if (loX < hiX && loY < hiY) {
                        int nX = hiX - loX, nY = hiY - loY;
                        int total = nX * nY;
                        for (int k = int(subIdx); k < total; k += int(M)) {
                            int dy = k / nX;
                            int dx = k - dy * nX;
                            int fx = loX + dx, fy = loY + dy;
                            int fBase = ((fy - fy0) * cW + (fx - fx0)) * 3;
                            float3 za = float3(float(tgZa[fBase]), float(tgZa[fBase + 1]), float(tgZa[fBase + 2]));
                            float3 zb = float3(float(tgZb[fBase]), float(tgZb[fBase + 1]), float(tgZb[fBase + 2]));
                            float3 z = fma(fEff, za, gEff * zb);
                            float3 amount = cloud_positive_eval(gp, z, qlut);
                            float3 d = saturate(amount + offset);
                            float3 light = paper_light_fast(unit_lut_domain(d, print.domainMin.xyz, print.domainMax.xyz), lut, print);
                            long2 cell = long2(fx, fy);
                            long2 overlap = min((cell + 1) * outSz, myR) - max(cell * outSz, myL);
                            float2 weight = float2(overlap) * invFull;
                            rgb += light * (weight.x * weight.y);
                        }
                    }
                }
                if (fx0 + maxCW < fineMax.x || fy0 + maxCH < fineMax.y) {
                    threadgroup_barrier(mem_flags::mem_threadgroup);
                }
            }
        }

        // Phase 4: Zero-atomic reduction across M cooperating threads and write output.
        if (M <= 32u) {
            if (M >= 2u)  { rgb += simd_shuffle_xor(rgb, 1u); }
            if (M >= 4u)  { rgb += simd_shuffle_xor(rgb, 2u); }
            if (M >= 8u)  { rgb += simd_shuffle_xor(rgb, 4u); }
            if (M >= 16u) { rgb += simd_shuffle_xor(rgb, 8u); }
            if (M >= 32u) { rgb += simd_shuffle_xor(rgb, 16u); }
            if (subIdx == 0u && validPix) {
                half3 stored = print_storage(tone_curves(manual_print(presence_print(rgb, presence), manual), curves, cp), cp);
                out.write(float4(float3(stored), p.toned ? 1.f : pixel.a), uint2(myId));
            }
        } else {
            // M == 256 (1x1 output tile for extreme downscales): reduce across 8 SIMD groups via tg.
            threadgroup_barrier(mem_flags::mem_threadgroup);
            float3 s = simd_sum(rgb);
            threadgroup float4 *tgRed = (threadgroup float4 *)tg;
            if (laneId == 0u) { tgRed[simdId] = float4(s, 0.f); }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (linear == 0u && validPix) {
                float3 total(0.f);
                for (uint g = 0u; g < simdCount; g++) { total += tgRed[g].rgb; }
                half3 stored = print_storage(tone_curves(manual_print(presence_print(total, presence), manual), curves, cp), cp);
                out.write(float4(float3(stored), p.toned ? 1.f : pixel.a), uint2(myId));
            }
        }
    }

    // Strip pipeline for large frames: single-iteration 256-thread innovation+H-blur (zero idle tail!),
    // keeping strip intermediates resident in SLC cache with minimal register pressure.
    kernel void cloud_strip_h(texture2d<half,access::write> stripHA [[texture(0)]],
                              texture2d<half,access::write> stripHB [[texture(1)]],
                              constant CloudBrick &p [[buffer(0)]], constant float2 *tap [[buffer(1)]],
                              uint2 tgid [[threadgroup_position_in_grid]],
                              uint2 tid [[thread_position_in_threadgroup]]) {
        threadgroup float4 tgInnov[256];
        int rL = p.radiusL, rS = p.radiusS;
        int tileStep = p.chunkW; // 256 - 2 * rL (guarantees innovW <= 256 -> single pass!)
        int tileX0 = int(tgid.x) * tileStep;
        int x = tileX0 + int(tid.x);
        int ry = int(tgid.y);
        int fy = p.fineOrigin.y - rL + ry;
        int gx0 = tileX0 + p.grainOrigin.x;
        int gy = fy + p.grainOrigin.y;
        int cols = min(tileStep, p.full.x - tileX0);
        int fineRows = p.fineLimit.y - p.fineOrigin.y;

        // Band S (skip rows outside [rL - rS, rL + fineRows + rS))
        if (ry >= rL - rS && ry < rL + fineRows + rS) {
            int innovW = cols + 2 * rS;
            uint yHash = grain_hash(as_type<uint>(gy) ^ p.seed);
            if (int(tid.x) < innovW) {
                uint h = grain_hash(as_type<uint>(gx0 - rS + int(tid.x)) ^ yHash);
                float3 z;
                for (uint c = 0u; c < 3u; c++) {
                    uint a = grain_hash(h + 0x9e3779b9u * c), b = grain_hash(a + 0x85ebca6bu);
                    z[c] = sqrt(-2.f * log(grain_uniform(a))) * cos(6.28318530718f * grain_uniform(b));
                }
                tgInnov[tid.x] = float4(z, 0.f);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (int(tid.x) < cols) {
                int center = int(tid.x) + rS;
                float3 acc = tap[0].x * tgInnov[center].xyz;
                for (int i = 1; i <= rS; i++) {
                    acc += tap[i].x * (tgInnov[center - i].xyz + tgInnov[center + i].xyz);
                }
                stripHA.write(half4(half3(acc), 0.h), uint2(x, ry));
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }

        // Band L
        int innovW = cols + 2 * rL;
        uint yHashL = grain_hash(as_type<uint>(gy) ^ (p.seed ^ 0xc2b2ae35u));
        if (int(tid.x) < innovW) {
            uint h = grain_hash(as_type<uint>(gx0 - rL + int(tid.x)) ^ yHashL);
            float3 z;
            for (uint c = 0u; c < 3u; c++) {
                uint a = grain_hash(h + 0x9e3779b9u * c), b = grain_hash(a + 0x85ebca6bu);
                z[c] = sqrt(-2.f * log(grain_uniform(a))) * cos(6.28318530718f * grain_uniform(b));
            }
            tgInnov[tid.x] = float4(z, 0.f);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (int(tid.x) < cols) {
            int center = int(tid.x) + rL;
            float3 acc = tap[0].y * tgInnov[center].xyz;
            for (int i = 1; i <= rL; i++) {
                acc += tap[i].y * (tgInnov[center - i].xyz + tgInnov[center + i].xyz);
            }
            stripHB.write(half4(half3(acc), 0.h), uint2(x, ry));
        }
    }

    kernel void cloud_strip_v(texture2d<half,access::read> stripHA [[texture(0)]],
                              texture2d<half,access::read> stripHB [[texture(1)]],
                              texture2d<half,access::write> stripA [[texture(2)]],
                              texture2d<half,access::write> stripB [[texture(3)]],
                              constant CloudBrick &p [[buffer(0)]], constant float2 *tap [[buffer(1)]],
                              threadgroup half4 *tgRows [[threadgroup(0)]],
                              uint2 tgid [[threadgroup_position_in_grid]],
                              uint2 tid [[thread_position_in_threadgroup]]) {
        int x = int(tgid.x) * 32 + int(tid.x);
        int tileY0 = int(tgid.y) * 16;
        int fineRows = p.fineLimit.y - p.fineOrigin.y;
        int rL = p.radiusL, rS = p.radiusS;
        int maxHRow = fineRows + 2 * rL - 1;
        bool inX = x < p.full.x;

        // Band S vertical blur
        {
            int loadRows = 16 + 2 * rS;
            for (int ly = int(tid.y); ly < loadRows; ly += 8) {
                int srcY = clamp(tileY0 + ly - rS + rL, 0, maxHRow);
                tgRows[ly * 32 + int(tid.x)] = inX ? stripHA.read(uint2(x, srcY)) : half4(0.h);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (inX) {
                for (int pIdx = 0; pIdx < 2; pIdx++) {
                    int cy = tileY0 + int(tid.y) + pIdx * 8;
                    if (cy >= fineRows) { continue; }
                    int row0 = int(tid.y) + pIdx * 8 + rS;
                    float3 acc = tap[0].x * float3(tgRows[row0 * 32 + int(tid.x)].xyz);
                    for (int i = 1; i <= rS; i++) {
                        acc += tap[i].x * (float3(tgRows[(row0 - i) * 32 + int(tid.x)].xyz)
                                         + float3(tgRows[(row0 + i) * 32 + int(tid.x)].xyz));
                    }
                    stripA.write(half4(half3(acc), 0.h), uint2(x, cy));
                }
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }

        // Band L vertical blur
        {
            int loadRows = 16 + 2 * rL;
            for (int ly = int(tid.y); ly < loadRows; ly += 8) {
                int srcY = clamp(tileY0 + ly, 0, maxHRow);
                tgRows[ly * 32 + int(tid.x)] = inX ? stripHB.read(uint2(x, srcY)) : half4(0.h);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (inX) {
                for (int pIdx = 0; pIdx < 2; pIdx++) {
                    int cy = tileY0 + int(tid.y) + pIdx * 8;
                    if (cy >= fineRows) { continue; }
                    int row0 = int(tid.y) + pIdx * 8 + rL;
                    float3 acc = tap[0].y * float3(tgRows[row0 * 32 + int(tid.x)].xyz);
                    for (int i = 1; i <= rL; i++) {
                        acc += tap[i].y * (float3(tgRows[(row0 - i) * 32 + int(tid.x)].xyz)
                                         + float3(tgRows[(row0 + i) * 32 + int(tid.x)].xyz));
                    }
                    stripB.write(half4(half3(acc), 0.h), uint2(x, cy));
                }
            }
        }
    }

    kernel void cloud_strip_print_native(texture2d<float,access::read> dye [[texture(0)]],
                                         texture2d<float,access::write> out [[texture(1)]],
                                         texture3d<half,access::read> lut [[texture(2)]],
                                         texture2d<float,access::read> curves [[texture(3)]],
                                         texture2d<float,access::sample> qlut [[texture(4)]],
                                         texture2d<half,access::read> stripHA [[texture(5)]],
                                         texture2d<half,access::read> stripHB [[texture(6)]],
                                         constant CloudBrick &p [[buffer(0)]], constant float2 *tap [[buffer(1)]],
                                         constant float4 *grain [[buffer(2)]], constant PrintParams &print [[buffer(3)]],
                                         constant ManualCurveParameters &manual [[buffer(4)]], constant ToneCurveParameters &cp [[buffer(5)]],
                                         constant PresencePrintParameters &presence [[buffer(6)]], constant float4 *tone [[buffer(7)]],
                                         constant PrintToneTableInfo &info [[buffer(8)]], constant float *sharpWeights [[buffer(9)]],
                                         threadgroup half *tg [[threadgroup(0)]],
                                         uint2 tgid [[threadgroup_position_in_grid]],
                                         uint2 tid [[thread_position_in_threadgroup]]) {
        uint linear = tid.y * 32u + tid.x;
        int tileX0 = int(tgid.x) * 32;
        int localY0 = int(tgid.y) * 16;
        int stripY0 = p.origin.y;
        int stripRows = p.fineLimit.y - p.fineOrigin.y;
        int stripYEnd = stripY0 + stripRows;
        int2 tileOrigin = int2(tileX0, stripY0 + localY0);
        int x = tileX0 + int(tid.x);
        bool inX = x < p.outputSize.x;

        // Read both output pixels ONCE and keep them in registers across sharpening & V-blur!
        float4 pix[2];
        int y0 = tileOrigin.y + int(tid.y);
        int y1 = y0 + 8;
        int2 lastDye = int2(dye.get_width() - 1, dye.get_height() - 1);
        pix[0] = (inX && y0 < stripYEnd) ? dye.read(uint2(x, y0)) : dye.read(uint2(clamp(int2(x, y0), int2(0), lastDye)));
        pix[1] = (inX && y1 < stripYEnd) ? dye.read(uint2(x, y1)) : dye.read(uint2(clamp(int2(x, y1), int2(0), lastDye)));

        // Phase 1: Sharpening (only if sr > 0 && sr <= 6; center 32x16 comes straight from pix[0..1]!)
        float sharpDetail[2] = { 0.f, 0.f };
        int r1 = int(print.sharpenRadius), r2 = int(print.scalingRadius);
        int sr = max(r1, r2);
        if (sr > 0 && sr <= 6) {
            float3 luma = float3(print.lumaR, print.lumaG, print.lumaB);
            int lumaW = 32 + 2 * sr;
            int lumaH = 16 + 2 * sr;
            int totalLuma = lumaW * lumaH;
            threadgroup float *tgLuma = (threadgroup float *)tg;
            threadgroup float *tgHBlur = tgLuma + ((totalLuma + 3) & ~3);
            float center[2] = { dot(luma, pix[0].rgb), dot(luma, pix[1].rgb) };
            tgLuma[(int(tid.y) + sr) * lumaW + (int(tid.x) + sr)] = center[0];
            tgLuma[(int(tid.y) + 8 + sr) * lumaW + (int(tid.x) + sr)] = center[1];
            // Zero-division border apron load for 32x16 tile (tid.x in 0..31, tid.y in 0..7, sr <= 6).
            if (int(tid.y) < sr) {
                int lyTop = int(tid.y);
                int lyBot = int(tid.y) + sr + 16;
                int syTop = clamp(tileOrigin.y + lyTop - sr, 0, lastDye.y);
                int syBot = clamp(tileOrigin.y + lyBot - sr, 0, lastDye.y);
                int sx0 = clamp(tileOrigin.x + int(tid.x) - sr, 0, lastDye.x);
                tgLuma[lyTop * lumaW + int(tid.x)] = dot(luma, dye.read(uint2(sx0, syTop)).rgb);
                tgLuma[lyBot * lumaW + int(tid.x)] = dot(luma, dye.read(uint2(sx0, syBot)).rgb);
                int lx1 = int(tid.x) + 32;
                if (lx1 < lumaW) {
                    int sx1 = clamp(tileOrigin.x + lx1 - sr, 0, lastDye.x);
                    tgLuma[lyTop * lumaW + lx1] = dot(luma, dye.read(uint2(sx1, syTop)).rgb);
                    tgLuma[lyBot * lumaW + lx1] = dot(luma, dye.read(uint2(sx1, syBot)).rgb);
                }
            }
            if (int(tid.x) < 2 * sr) {
                int lx = int(tid.x) < sr ? int(tid.x) : (int(tid.x) + 32);
                int sx = clamp(tileOrigin.x + lx - sr, 0, lastDye.x);
                int ly0 = int(tid.y) + sr, ly1 = ly0 + 8;
                int sy0 = clamp(tileOrigin.y + int(tid.y), 0, lastDye.y);
                int sy1 = clamp(tileOrigin.y + int(tid.y) + 8, 0, lastDye.y);
                tgLuma[ly0 * lumaW + lx] = dot(luma, dye.read(uint2(sx, sy0)).rgb);
                tgLuma[ly1 * lumaW + lx] = dot(luma, dye.read(uint2(sx, sy1)).rgb);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            float sensor[2] = { center[0], center[1] };
            if (r1 > 0) {
                int hRows = 16 + 2 * r1;
                for (int idx = int(linear); idx < hRows * 32; idx += 256) {
                    int hy = idx >> 5;
                    int hx = idx & 31;
                    int srcY = hy + (sr - r1);
                    float s = 0.f;
                    int rowBase = srcY * lumaW + hx + sr;
                    for (int xx = -r1; xx <= r1; xx++) { s += sharpWeights[xx + r1] * tgLuma[rowBase + xx]; }
                    tgHBlur[idx] = s;
                }
                threadgroup_barrier(mem_flags::mem_threadgroup);
                for (int pIdx = 0; pIdx < 2; pIdx++) {
                    float s = 0.f;
                    int row0 = int(tid.y) + pIdx * 8 + r1;
                    for (int yy = -r1; yy <= r1; yy++) { s += sharpWeights[yy + r1] * tgHBlur[(row0 + yy) * 32 + int(tid.x)]; }
                    sensor[pIdx] = s;
                }
            }
            float scaling[2] = { center[0], center[1] };
            if (r2 > 0) {
                threadgroup_barrier(mem_flags::mem_threadgroup);
                constant float *sw2 = sharpWeights + 2 * r1 + 1;
                int hRows = 16 + 2 * r2;
                for (int idx = int(linear); idx < hRows * 32; idx += 256) {
                    int hy = idx >> 5;
                    int hx = idx & 31;
                    int srcY = hy + (sr - r2);
                    float s = 0.f;
                    int rowBase = srcY * lumaW + hx + sr;
                    for (int xx = -r2; xx <= r2; xx++) { s += sw2[xx + r2] * tgLuma[rowBase + xx]; }
                    tgHBlur[idx] = s;
                }
                threadgroup_barrier(mem_flags::mem_threadgroup);
                for (int pIdx = 0; pIdx < 2; pIdx++) {
                    float s = 0.f;
                    int row0 = int(tid.y) + pIdx * 8 + r2;
                    for (int yy = -r2; yy <= r2; yy++) { s += sw2[yy + r2] * tgHBlur[(row0 + yy) * 32 + int(tid.x)]; }
                    scaling[pIdx] = s;
                }
            }
            float thresh2 = print.sharpenThreshold * print.sharpenThreshold;
            for (int pIdx = 0; pIdx < 2; pIdx++) {
                float detail = print.sharpenAmount * (center[pIdx] - sensor[pIdx])
                             + print.scalingAmount * (center[pIdx] - scaling[pIdx]);
                float squared = detail * detail;
                sharpDetail[pIdx] = detail * squared / max(squared + thresh2, 1e-20f);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }

        // Phase 2: Coalesced vertical blur directly from SLC-resident stripHA & stripHB (1 band at a time).
        int rL = p.radiusL, rS = p.radiusS;
        int maxHRow = stripRows + 2 * rL - 1;
        threadgroup half4 *tgRows = (threadgroup half4 *)tg;

        float3 za[2], zb[2];
        {
            int loadRows = 16 + 2 * rS;
            for (int ly = int(tid.y); ly < loadRows; ly += 8) {
                int srcY = clamp(localY0 + ly - rS + rL, 0, maxHRow);
                tgRows[ly * 32 + int(tid.x)] = inX ? stripHA.read(uint2(x, srcY)) : half4(0.h);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            for (int pIdx = 0; pIdx < 2; pIdx++) {
                int row0 = int(tid.y) + pIdx * 8 + rS;
                float3 acc = tap[0].x * float3(tgRows[row0 * 32 + int(tid.x)].xyz);
                for (int i = 1; i <= rS; i++) {
                    acc += tap[i].x * (float3(tgRows[(row0 - i) * 32 + int(tid.x)].xyz)
                                     + float3(tgRows[(row0 + i) * 32 + int(tid.x)].xyz));
                }
                za[pIdx] = acc;
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
        {
            int loadRows = 16 + 2 * rL;
            for (int ly = int(tid.y); ly < loadRows; ly += 8) {
                int srcY = clamp(localY0 + ly, 0, maxHRow);
                tgRows[ly * 32 + int(tid.x)] = inX ? stripHB.read(uint2(x, srcY)) : half4(0.h);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            for (int pIdx = 0; pIdx < 2; pIdx++) {
                int row0 = int(tid.y) + pIdx * 8 + rL;
                float3 acc = tap[0].y * float3(tgRows[row0 * 32 + int(tid.x)].xyz);
                for (int i = 1; i <= rL; i++) {
                    acc += tap[i].y * (float3(tgRows[(row0 - i) * 32 + int(tid.x)].xyz)
                                     + float3(tgRows[(row0 + i) * 32 + int(tid.x)].xyz));
                }
                zb[pIdx] = acc;
            }
        }

        if (!inX) { return; }
        float3 baseOffset = float3(print.offsetR, print.offsetG, print.offsetB);
        for (int pIdx = 0; pIdx < 2; pIdx++) {
            int y = tileOrigin.y + int(tid.y) + pIdx * 8;
            if (y >= stripYEnd) { continue; }
            int2 id = int2(x, y);
            float4 pixel = pix[pIdx];
            float3 offset = baseOffset + sharpDetail[pIdx];
            if (sr > 6) {
                float3 luma = float3(print.lumaR, print.lumaG, print.lumaB);
                float center = dot(pixel.rgb, luma);
                float sensor = r1 > 0 ? cloud_blurred_luma(dye, id, r1, luma, sharpWeights) : center;
                float scaling = r2 > 0 ? cloud_blurred_luma(dye, id, r2, luma, sharpWeights + 2 * r1 + 1) : center;
                float detail = print.sharpenAmount * (center - sensor) + print.scalingAmount * (center - scaling);
                float squared = detail * detail;
                offset += detail * squared / max(squared + print.sharpenThreshold * print.sharpenThreshold, 1e-20f);
            }
            if (p.toned) { offset += print_tone_amounts(half4(pixel), tone, info); }
            float3 sigma, share;
            for (int c = 0; c < 3; c++) {
                float vx = saturate(pixel[c]) * 255.f;
                int i = min(int(vx), 254);
                float frac = vx - float(i);
                sigma[c] = mix(grain[i][c], grain[i + 1][c], frac) * p.amount;
                share[c] = mix(grain[i].w, grain[i + 1].w, frac);
            }
            float3 f = sqrt(share) * p.ratios.x, g = sqrt(1.f - share) * p.ratios.y;
            float3 rms = sqrt(f * f + g * g);
            float3 invRms = 1.f / max(rms, 1e-12f);
            float3 z = (f * za[pIdx] + g * zb[pIdx]) * invRms;
            CloudGammaPrep gp = cloud_prep_gamma(pixel.rgb, sigma * rms);
            float3 amount = cloud_positive_eval(gp, z, qlut);
            float3 d = saturate(amount + offset);
            float3 rgb = paper_light_fast(unit_lut_domain(d, print.domainMin.xyz, print.domainMax.xyz), lut, print);
            half3 stored = print_storage(tone_curves(manual_print(presence_print(rgb, presence), manual), curves, cp), cp);
            out.write(float4(float3(stored), p.toned ? 1.f : pixel.a), uint2(id));
        }
    }

    kernel void cloud_strip_print_reduced(texture2d<float,access::read> dye [[texture(0)]],
                                          texture2d<float,access::write> out [[texture(1)]],
                                          texture3d<half,access::read> lut [[texture(2)]],
                                          texture2d<float,access::read> curves [[texture(3)]],
                                          texture2d<float,access::sample> qlut [[texture(4)]],
                                          texture2d<half,access::read> stripA [[texture(5)]],
                                          texture2d<half,access::read> stripB [[texture(6)]],
                                          constant CloudBrick &p [[buffer(0)]], constant float2 *tap [[buffer(1)]],
                                          constant float4 *grain [[buffer(2)]], constant PrintParams &print [[buffer(3)]],
                                          constant ManualCurveParameters &manual [[buffer(4)]], constant ToneCurveParameters &cp [[buffer(5)]],
                                          constant PresencePrintParameters &presence [[buffer(6)]], constant float4 *tone [[buffer(7)]],
                                          constant PrintToneTableInfo &info [[buffer(8)]], constant float *sharpWeights [[buffer(9)]],
                                          threadgroup half *tg [[threadgroup(0)]],
                                          uint2 tgid [[threadgroup_position_in_grid]],
                                          uint linear [[thread_index_in_threadgroup]],
                                          uint laneId [[thread_index_in_simdgroup]]) {
        int ow = p.tileWidth, oh = p.tileHeight;
        int stripY0 = p.origin.y;
        int stripYEnd = p.chunkH; // re-used as stripY1
        int2 tileOrigin = int2(int(tgid.x) * ow, stripY0 + int(tgid.y) * oh);
        int2 tileEnd = min(tileOrigin + int2(ow, oh), int2(p.outputSize.x, stripYEnd));
        int countX = tileEnd.x - tileOrigin.x;
        int countY = tileEnd.y - tileOrigin.y;
        uint shiftM = p.shiftM;
        uint M = 1u << shiftM;
        uint pixIdx = linear >> shiftM;
        uint subIdx = linear & (M - 1u);
        int localX = int(pixIdx) % ow;
        int localY = int(pixIdx) / ow;
        int2 myId = tileOrigin + int2(localX, localY);
        bool validPix = (localX < countX && localY < countY);

        // Phase 1: Cooperative separable sharpening (only if sr > 0 && sr <= 6).
        float sharpenDetail = 0.f;
        int r1 = int(print.sharpenRadius), r2 = int(print.scalingRadius);
        int sr = max(r1, r2);
        if (sr > 0 && sr <= 6) {
            float3 luma = float3(print.lumaR, print.lumaG, print.lumaB);
            int lumaW = ow + 2 * sr;
            int lumaH = oh + 2 * sr;
            int totalLuma = lumaW * lumaH;
            threadgroup float *tgLuma = (threadgroup float *)tg;
            threadgroup float *tgHBlur = tgLuma + ((totalLuma + 3) & ~3);
            int2 last = int2(dye.get_width() - 1, dye.get_height() - 1);
            for (int idx = int(linear); idx < totalLuma; idx += 256) {
                int ly = idx / lumaW;
                int lx = idx - ly * lumaW;
                uint2 loc = uint2(clamp(tileOrigin + int2(lx - sr, ly - sr), int2(0), last));
                tgLuma[idx] = dot(luma, dye.read(loc).rgb);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            bool needSharp = validPix && subIdx == 0u;
            float center = needSharp ? tgLuma[(localY + sr) * lumaW + (localX + sr)] : 0.f;
            float sensor = center;
            if (r1 > 0) {
                int hRows = oh + 2 * r1;
                int totalH = hRows * ow;
                for (int idx = int(linear); idx < totalH; idx += 256) {
                    int hy = idx / ow;
                    int hx = idx - hy * ow;
                    int srcY = hy + (sr - r1);
                    float s = 0.f;
                    int rowBase = srcY * lumaW + hx + sr;
                    for (int x = -r1; x <= r1; x++) { s += sharpWeights[x + r1] * tgLuma[rowBase + x]; }
                    tgHBlur[idx] = s;
                }
                threadgroup_barrier(mem_flags::mem_threadgroup);
                if (needSharp) {
                    sensor = 0.f;
                    int row0 = localY + r1;
                    for (int y = -r1; y <= r1; y++) { sensor += sharpWeights[y + r1] * tgHBlur[(row0 + y) * ow + localX]; }
                }
            }
            float scaling = center;
            if (r2 > 0) {
                threadgroup_barrier(mem_flags::mem_threadgroup);
                constant float *sw2 = sharpWeights + 2 * r1 + 1;
                int hRows = oh + 2 * r2;
                int totalH = hRows * ow;
                for (int idx = int(linear); idx < totalH; idx += 256) {
                    int hy = idx / ow;
                    int hx = idx - hy * ow;
                    int srcY = hy + (sr - r2);
                    float s = 0.f;
                    int rowBase = srcY * lumaW + hx + sr;
                    for (int x = -r2; x <= r2; x++) { s += sw2[x + r2] * tgLuma[rowBase + x]; }
                    tgHBlur[idx] = s;
                }
                threadgroup_barrier(mem_flags::mem_threadgroup);
                if (needSharp) {
                    scaling = 0.f;
                    int row0 = localY + r2;
                    for (int y = -r2; y <= r2; y++) { scaling += sw2[y + r2] * tgHBlur[(row0 + y) * ow + localX]; }
                }
            }
            if (needSharp) {
                float detail = print.sharpenAmount * (center - sensor) + print.scalingAmount * (center - scaling);
                float squared = detail * detail;
                sharpenDetail = detail * squared / max(squared + print.sharpenThreshold * print.sharpenThreshold, 1e-20f);
            }
        }

        // Phase 2: Per-output-pixel prep, SIMD-broadcast across M partner lanes (zero TG memory!).
        float4 pixel(0.f);
        float3 offset(0.f);
        float3 fEff(0.f), gEff(0.f);
        CloudGammaPrep gp;
        gp.aEff = float3(0.f); gp.c0 = float3(1.f); gp.c1 = float3(0.f);
        gp.vCoord = float3(0.5f); gp.sigmaRms = float3(0.f); gp.mode = 0u;

        if (validPix && subIdx == 0u) {
            pixel = dye.read(uint2(myId));
            offset = float3(print.offsetR, print.offsetG, print.offsetB) + sharpenDetail;
            if (sr > 6) {
                float3 luma = float3(print.lumaR, print.lumaG, print.lumaB);
                float center = dot(pixel.rgb, luma);
                float sensor = r1 > 0 ? cloud_blurred_luma(dye, myId, r1, luma, sharpWeights) : center;
                float scaling = r2 > 0 ? cloud_blurred_luma(dye, myId, r2, luma, sharpWeights + 2 * r1 + 1) : center;
                float detail = print.sharpenAmount * (center - sensor) + print.scalingAmount * (center - scaling);
                float squared = detail * detail;
                offset += detail * squared / max(squared + print.sharpenThreshold * print.sharpenThreshold, 1e-20f);
            }
            if (p.toned) { offset += print_tone_amounts(half4(pixel), tone, info); }
            float3 sigma, share;
            for (int c = 0; c < 3; c++) {
                float vx = saturate(pixel[c]) * 255.f;
                int i = min(int(vx), 254);
                float frac = vx - float(i);
                sigma[c] = mix(grain[i][c], grain[i + 1][c], frac) * p.amount;
                share[c] = mix(grain[i].w, grain[i + 1].w, frac);
            }
            float3 f = sqrt(share) * p.ratios.x, g = sqrt(1.f - share) * p.ratios.y;
            float3 rms = sqrt(f * f + g * g);
            float3 invRms = 1.f / max(rms, 1e-12f);
            fEff = f * invRms;
            gEff = g * invRms;
            gp = cloud_prep_gamma(pixel.rgb, sigma * rms);
        }
        if (M > 1u) {
            uint srcLane = laneId & ~(M - 1u);
            offset = simd_shuffle(offset, srcLane);
            fEff = simd_shuffle(fEff, srcLane);
            gEff = simd_shuffle(gEff, srcLane);
            gp.aEff = simd_shuffle(gp.aEff, srcLane);
            gp.c0 = simd_shuffle(gp.c0, srcLane);
            gp.c1 = simd_shuffle(gp.c1, srcLane);
            gp.vCoord = simd_shuffle(gp.vCoord, srcLane);
            gp.sigmaRms = simd_shuffle(gp.sigmaRms, srcLane);
            gp.mode = simd_shuffle(gp.mode, srcLane);
        }

        // Phase 3: Direct SLC-cached reads from stripA & stripB (zero integer division, zero long2 in loop!).
        float3 rgb(0.f);
        if (validPix) {
            long2 outSz = long2(p.outputSize), fullSz = long2(p.full);
            long2 myL = long2(myId) * fullSz, myR = myL + fullSz;
            int2 myLo = int2(myL / outSz), myHi = int2((myR + outSz - 1) / outSz);
            int nX = myHi.x - myLo.x, nY = myHi.y - myLo.y;
            int fineTop = p.fineOrigin.y;
            float2 invFull = 1.f / float2(p.full);
            float wxMid = float(outSz.x) * invFull.x;
            float wyMid = float(outSz.y) * invFull.y;
            float wxLo = nX == 1 ? 1.f : float((long(myLo.x) + 1) * outSz.x - myL.x) * invFull.x;
            float wxHi = nX == 1 ? 1.f : float(myR.x - long(myHi.x - 1) * outSz.x) * invFull.x;
            float wyLo = nY == 1 ? 1.f : float((long(myLo.y) + 1) * outSz.y - myL.y) * invFull.y;
            float wyHi = nY == 1 ? 1.f : float(myR.y - long(myHi.y - 1) * outSz.y) * invFull.y;
            float3 domMin = print.domainMin.xyz, domMax = print.domainMax.xyz;
            float3 invDom = 1.f / (domMax - domMin);
            if (M == 1u) {
                for (int dy = 0; dy < nY; dy++) {
                    float wy = dy == 0 ? wyLo : (dy == nY - 1 ? wyHi : wyMid);
                    uint sy = uint(myLo.y + dy - fineTop);
                    float3 rowSum(0.f);
                    for (int dx = 0; dx < nX; dx++) {
                        float wx = dx == 0 ? wxLo : (dx == nX - 1 ? wxHi : wxMid);
                        uint2 sLoc = uint2(uint(myLo.x + dx), sy);
                        float3 za = float3(stripA.read(sLoc).xyz);
                        float3 zb = float3(stripB.read(sLoc).xyz);
                        float3 z = fma(fEff, za, gEff * zb);
                        float3 amount = cloud_positive_eval(gp, z, qlut);
                        float3 d = (clamp(saturate(amount + offset), domMin, domMax) - domMin) * invDom;
                        rowSum += paper_light_fast(d, lut, print) * wx;
                    }
                    rgb += rowSum * wy;
                }
            } else {
                int total = nX * nY;
                int dy = 0, dx = int(subIdx);
                while (dx >= nX) { dx -= nX; dy++; }
                for (int k = int(subIdx); k < total; k += int(M)) {
                    float wx = dx == 0 ? wxLo : (dx == nX - 1 ? wxHi : wxMid);
                    float wy = dy == 0 ? wyLo : (dy == nY - 1 ? wyHi : wyMid);
                    uint2 sLoc = uint2(uint(myLo.x + dx), uint(myLo.y + dy - fineTop));
                    float3 za = float3(stripA.read(sLoc).xyz);
                    float3 zb = float3(stripB.read(sLoc).xyz);
                    float3 z = fma(fEff, za, gEff * zb);
                    float3 amount = cloud_positive_eval(gp, z, qlut);
                    float3 d = (clamp(saturate(amount + offset), domMin, domMax) - domMin) * invDom;
                    rgb += paper_light_fast(d, lut, print) * (wx * wy);
                    dx += int(M);
                    while (dx >= nX) { dx -= nX; dy++; }
                }
            }
        }

        if (M >= 2u)  { rgb += simd_shuffle_xor(rgb, 1u); }
        if (M >= 4u)  { rgb += simd_shuffle_xor(rgb, 2u); }
        if (M >= 8u)  { rgb += simd_shuffle_xor(rgb, 4u); }
        if (M >= 16u) { rgb += simd_shuffle_xor(rgb, 8u); }
        if (M >= 32u) { rgb += simd_shuffle_xor(rgb, 16u); }
        if (subIdx == 0u && validPix) {
            half3 stored = print_storage(tone_curves(manual_print(presence_print(rgb, presence), manual), curves, cp), cp);
            out.write(float4(float3(stored), p.toned ? 1.f : pixel.a), uint2(myId));
        }
    }

    kernel void optical_paper(texture2d<float,access::read_write> paper [[texture(0)]],
                              texture3d<half,access::read> lut [[texture(1)]],
                              texture2d<float,access::read> curves [[texture(2)]],
                              constant PrintParams &p [[buffer(0)]],constant float4 &stops [[buffer(1)]],
                              constant ManualCurveParameters &manual [[buffer(2)]],constant ToneCurveParameters &cp [[buffer(3)]],
                              constant PresencePrintParameters &presence [[buffer(4)]],constant float4 *tone [[buffer(5)]],
                              constant PrintToneTableInfo &info [[buffer(6)]],constant float4 &toneToStops [[buffer(7)]],
                              uint2 id [[thread_position_in_grid]]) {
        float4 pixel=paper.read(id);
        float3 s=stops.rgb;
        if(toneToStops.w>0.f) s+=print_tone_amounts(half4(pixel),tone,info)*toneToStops.xyz;
        float3 logPaper=(log2(max(pixel.rgb,1e-30f))+stops.w-s)*.3010299957f;
        float3 rgb=sample_tetrahedral(lut,unit_lut_domain(logPaper,p.domainMin.xyz,p.domainMax.xyz),p.lutSize);
        half3 out=print_storage(tone_curves(manual_print(presence_print(rgb,presence),manual),curves,cp),cp);
        paper.write(float4(float3(out),toneToStops.w>0.f ? 1.f : pixel.a),id);
    }

    """

    private static let negativeEdits = [
        ("device const float *toneTables [[buffer(2)]],",
         "device const float *toneTables [[buffer(2)]], constant float4 *toneTable [[buffer(3)]], constant PrintToneTableInfo &toneInfo [[buffer(4)]],"),
        ("outTexture.write(half4(half3(rgb), pixel.a), gid);", "outTexture.write(half4(half3(rgb), localBase), gid);"),
    ]

    // Today's line stays as it is and the dehazed base is made from what it leaves. Folded into one expression, or chosen by a
    // ternary, the compiler's rounding moved 6,954 of 98 million print values at Dehaze 0 (research R5).
    private static let localBaseLines = "half localBase = print_tone_base(pixel, uv, toneBase);\n        "
        + "if (presence.dehaze != 0u) { localBase = half(presence_dehazed_base(float(localBase) + log2(0.18f), uv, presence, dehazeField) - log2(0.18f)); }"

    private static let plainNegativeEdits = negativeEdits + [
        ("half4(half3(encoded), pixel.a)", "half4(half3(encoded), localBase)"),
        ("float3 encoded = encode_log(scene_at(float3(pixel.rgb), \(sceneArguments)), params);",
         localBaseLines + "\n        float3 encoded = encode_log(print_tone_colour(scene_at(float3(pixel.rgb), \(sceneArguments)), float(localBase), toneTable, toneInfo), params);"),
    ]

    // Halation is the film's own glow, so it joins after the burn has taken its colour.
    private static let halationNegativeEdits = negativeEdits + [
        ("float3 linear = scene_at(float3(pixel.rgb), \(sceneArguments));",
         localBaseLines + "\n        float3 linear = print_tone_colour(scene_at(float3(pixel.rgb), \(sceneArguments)), float(localBase), toneTable, toneInfo);"),
    ]

    private static let printEdits = [
        ("constant ToneCurveParameters &curveParams [[buffer(3)]],",
         "constant ToneCurveParameters &curveParams [[buffer(3)]], constant float4 *toneTable [[buffer(4)]], constant PrintToneTableInfo &toneInfo [[buffer(5)]],"),
        ("silver_storage(stored, params), pixel.a), gid);", "silver_storage(stored, params), half(1.0f)), gid);"),
    ]

    /// `name`'s kernel from `lut3D`, called `name_toned`, with `edits` made. Each edit must apply: a kernel that no longer
    /// reads as expected fails when the library is built, in every test that renders.
    private static func toned(_ name: String, edits: [(String, String)]) -> String {
        let opening = "kernel void \(name)("
        guard let start = lut3D.range(of: opening), let end = lut3D.range(of: "\n}\n", range: start.upperBound..<lut3D.endIndex) else {
            preconditionFailure("the kernel \(name) is not in the shader source")
        }
        var kernel = String(lut3D[start.lowerBound..<end.upperBound]).replacingOccurrences(of: opening, with: "kernel void \(name)_toned(")
        for (old, new) in edits {
            precondition(kernel.contains(old), "the kernel \(name) no longer has: \(old)")
            kernel = kernel.replacingOccurrences(of: old, with: new)
        }
        return kernel + "\n"
    }
}

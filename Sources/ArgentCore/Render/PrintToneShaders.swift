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

    // Where the table's first entry and its spacing sit, in stops against 0.18, and the gray a burn takes colour toward
    // where it is not the scene's (`followsGray`, read by the Negative LUT pass alone). It mirrors PrintToneTableInfo in Swift.
    struct PrintToneTableInfo {
        float start;
        float step;
        uint count;
        uint followsGray;
        float3 gray;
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
        if (info.followsGray != 0u && share > 0.0f) {
            // The same against the stock's own gray (`Stock.toneGray`), which that stock prints neutral: pale is pale on the light
            // as a share of that gray, and the colour goes toward that gray. A tungsten stock's is the 3200 K gray. The gray has
            // luminance 1, so the light keeps its own luminance here too: a burn takes its colour and not its exposure. Light
            // with no share to give takes the path below, which leaves it as it is to the bit.
            float3 balanced = scene / info.gray;
            float level = dot(balanced, float3(0.2627f, 0.6780f, 0.0593f));
            float range = max(max(balanced.r, balanced.g), balanced.b) - min(min(balanced.r, balanced.g), balanced.b);
            share *= 1.0f - smoothstep(0.5f, 1.0f, range / max(level, 1e-4f));
            return mix(scene, info.gray * dot(scene, float3(0.2627f, 0.6780f, 0.0593f)), share);
        }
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

    static inline float cloud_positive_fast(float a,float sigma,float z,texture2d<float,access::read> qlut) {
        if(a<=0.f || sigma<=0.f) return max(a,0.f);
        float cv=sigma/a, k=1.f/(cv*cv);
        if(k>=32.f) {
            float w=max(0.f,1.f-cv*cv/9.f+cv*z/3.f);
            return a*w*w*w;
        }
        if(k>=0.25f && abs(z)<=5.5f) {
            float fx=(z+5.5f)*(255.f/11.f);
            float fy=(log2(k)+2.f)*(127.f/7.f);
            uint x0=min(uint(fx),254u), y0=min(uint(fy),126u);
            float tx=fx-float(x0), ty=fy-float(y0);
            float c00=qlut.read(uint2(x0,y0)).r;
            float c10=qlut.read(uint2(x0+1u,y0)).r;
            float c01=qlut.read(uint2(x0,y0+1u)).r;
            float c11=qlut.read(uint2(x0+1u,y0+1u)).r;
            float c=mix(mix(c00,c10,tx),mix(c01,c11,tx),ty);
            return a*c*c*c;
        }
        return cloud_positive(a,sigma,z);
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
            float3 light=paper_light(unit_lut_domain(d,print.domainMin.xyz,print.domainMax.xyz),lut,print);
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
                                   texture2d<float,access::read> qlut [[texture(4)]],
                                   constant CloudBrick &p [[buffer(0)]], device const float2 *tap [[buffer(1)]],
                                   device const float4 *grain [[buffer(2)]], constant PrintParams &print [[buffer(3)]],
                                   constant ManualCurveParameters &manual [[buffer(4)]], constant ToneCurveParameters &cp [[buffer(5)]],
                                   constant PresencePrintParameters &presence [[buffer(6)]], constant float4 *tone [[buffer(7)]],
                                   constant PrintToneTableInfo &info [[buffer(8)]], constant float *sharpWeights [[buffer(9)]],
                                   uint2 tgid [[threadgroup_position_in_grid]], uint2 tid [[thread_position_in_threadgroup]]) {
        threadgroup half4 tgSmall[16 * 48];
        threadgroup half4 tgLarge[16 * 48];
        threadgroup float4 tgInnovS[4 * 48];
        threadgroup float4 tgInnovL[4 * 48];
        threadgroup float tgLuma[28 * 28];
        threadgroup float tgHBlur[16 * 28];

        uint linear = tid.y * 16u + tid.x;
        int2 tileOrigin = int2(tgid) * 16;
        int2 id = tileOrigin + int2(tid);
        int rows = 16 + 2 * p.radius;
        int innovW = 16 + 2 * p.radius;
        int baseX = tileOrigin.x + p.grainOrigin.x;
        int baseY = tileOrigin.y + p.grainOrigin.y - p.radius;

        for (int r0 = 0; r0 < rows; r0 += 4) {
            int rc = min(4, rows - r0);
            int totalInnov = rc * innovW;
            if (int(linear) < totalInnov) {
                int dr = int(linear) / innovW;
                int dx = int(linear) - dr * innovW;
                int2 c = int2(baseX + dx - p.radius, baseY + r0 + dr);
                tgInnovS[dr * 48 + dx] = float4(cloud_innovation(c, p.seed), 0.f);
                tgInnovL[dr * 48 + dx] = float4(cloud_innovation(c, p.seed ^ 0xc2b2ae35u), 0.f);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (int(linear) < rc * 16) {
                int dr = int(linear) >> 4;
                int col = int(linear) & 15;
                float3 a(0.f), b(0.f);
                int center = dr * 48 + col + p.radius;
                for (int i = -p.radius; i <= p.radius; i++) {
                    float2 w = tap[abs(i)];
                    a += w.x * tgInnovS[center + i].xyz;
                    b += w.y * tgInnovL[center + i].xyz;
                }
                int outIdx = (r0 + dr) * 16 + col;
                tgSmall[outIdx] = half4(half3(a), half(0));
                tgLarge[outIdx] = half4(half3(b), half(0));
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }

        float3 sharpenOffset(0.f);
        int r1 = int(print.sharpenRadius), r2 = int(print.scalingRadius);
        int sr = max(r1, r2);
        if (sr > 0 && sr <= 6) {
            float3 luma = float3(print.lumaR, print.lumaG, print.lumaB);
            int lumaW = 16 + 2 * sr;
            int totalLuma = lumaW * lumaW;
            int2 last = int2(dye.get_width() - 1, dye.get_height() - 1);
            for (int idx = int(linear); idx < totalLuma; idx += 256) {
                int ly = idx / lumaW;
                int lx = idx - ly * lumaW;
                uint2 loc = uint2(clamp(tileOrigin + int2(lx - sr, ly - sr), int2(0), last));
                tgLuma[idx] = dot(luma, dye.read(loc).rgb);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            float center = tgLuma[(int(tid.y) + sr) * lumaW + (int(tid.x) + sr)];
            float sensor = center;
            if (r1 > 0) {
                int hRows = 16 + 2 * r1;
                for (int idx = int(linear); idx < hRows * 16; idx += 256) {
                    int hy = idx >> 4;
                    int hx = idx & 15;
                    int srcY = hy + (sr - r1);
                    float s = 0.f;
                    for (int x = -r1; x <= r1; x++) { s += sharpWeights[x + r1] * tgLuma[srcY * lumaW + (hx + sr + x)]; }
                    tgHBlur[idx] = s;
                }
                threadgroup_barrier(mem_flags::mem_threadgroup);
                sensor = 0.f;
                for (int y = -r1; y <= r1; y++) { sensor += sharpWeights[y + r1] * tgHBlur[(int(tid.y) + r1 + y) * 16 + int(tid.x)]; }
            }
            float scaling = center;
            if (r2 > 0) {
                threadgroup_barrier(mem_flags::mem_threadgroup);
                constant float *sw2 = sharpWeights + 2 * r1 + 1;
                int hRows = 16 + 2 * r2;
                for (int idx = int(linear); idx < hRows * 16; idx += 256) {
                    int hy = idx >> 4;
                    int hx = idx & 15;
                    int srcY = hy + (sr - r2);
                    float s = 0.f;
                    for (int x = -r2; x <= r2; x++) { s += sw2[x + r2] * tgLuma[srcY * lumaW + (hx + sr + x)]; }
                    tgHBlur[idx] = s;
                }
                threadgroup_barrier(mem_flags::mem_threadgroup);
                scaling = 0.f;
                for (int y = -r2; y <= r2; y++) { scaling += sw2[y + r2] * tgHBlur[(int(tid.y) + r2 + y) * 16 + int(tid.x)]; }
            }
            float detail = print.sharpenAmount * (center - sensor) + print.scalingAmount * (center - scaling);
            float squared = detail * detail;
            sharpenOffset = float3(detail * squared / max(squared + print.sharpenThreshold * print.sharpenThreshold, 1e-20f));
        }

        if (id.x >= p.outputSize.x || id.y >= p.outputSize.y) return;
        float4 pixel = dye.read(uint2(id));
        float3 offset = float3(print.offsetR, print.offsetG, print.offsetB) + sharpenOffset;
        if (sr > 6) {
            float3 luma = float3(print.lumaR, print.lumaG, print.lumaB);
            float center = dot(pixel.rgb, luma);
            float sensor = r1 > 0 ? cloud_blurred_luma(dye, id, r1, luma, sharpWeights) : center;
            float scaling = r2 > 0 ? cloud_blurred_luma(dye, id, r2, luma, sharpWeights + 2 * r1 + 1) : center;
            float detail = print.sharpenAmount * (center - sensor) + print.scalingAmount * (center - scaling);
            float squared = detail * detail;
            offset += detail * squared / max(squared + print.sharpenThreshold * print.sharpenThreshold, 1e-20f);
        }
        if (p.toned) offset += print_tone_amounts(half4(pixel), tone, info);

        float3 sigma, share;
        for (int c = 0; c < 3; c++) {
            float x = saturate(pixel[c]) * 255.f; int i = min(int(x), 254);
            sigma[c] = mix(grain[i][c], grain[i + 1][c], x - i) * p.amount;
            share[c] = mix(grain[i].w, grain[i + 1].w, x - i);
        }
        float3 f = sqrt(share) * p.ratios.x, g = sqrt(1.f - share) * p.ratios.y;
        float3 rms = sqrt(f * f + g * g);

        float3 za(0.f), zb(0.f);
        int baseRow = int(tid.y) + p.radius;
        for (int i = -p.radius; i <= p.radius; i++) {
            float2 w = tap[abs(i)];
            int idx = (baseRow + i) * 16 + int(tid.x);
            za += w.x * float3(tgSmall[idx].xyz);
            zb += w.y * float3(tgLarge[idx].xyz);
        }
        float3 z = (f * za + g * zb) / max(rms, 1e-12f), amount;
        for (int c = 0; c < 3; c++) amount[c] = cloud_positive_fast(pixel[c], sigma[c] * rms[c], z[c], qlut);
        float3 d = saturate(amount + offset);
        float3 rgb = paper_light(unit_lut_domain(d, print.domainMin.xyz, print.domainMax.xyz), lut, print);
        half3 stored = print_storage(tone_curves(manual_print(presence_print(rgb, presence), manual), curves, cp), cp);
        out.write(float4(float3(stored), p.toned ? 1.f : pixel.a), uint2(id));
    }

    kernel void cloud_print_output_tile(texture2d<float,access::read> dye [[texture(0)]],
                                        texture2d<float,access::write> out [[texture(1)]],
                                        texture3d<half,access::read> lut [[texture(2)]],
                                        texture2d<float,access::read> curves [[texture(3)]],
                                        texture2d<float,access::read> qlut [[texture(4)]],
                                        constant CloudBrick &p [[buffer(0)]], device const float2 *tap [[buffer(1)]],
                                        device const float4 *grain [[buffer(2)]], constant PrintParams &print [[buffer(3)]],
                                        constant ManualCurveParameters &manual [[buffer(4)]], constant ToneCurveParameters &cp [[buffer(5)]],
                                        constant PresencePrintParameters &presence [[buffer(6)]], constant float4 *tone [[buffer(7)]],
                                        constant PrintToneTableInfo &info [[buffer(8)]], constant float *sharpWeights [[buffer(9)]],
                                        uint2 tgid [[threadgroup_position_in_grid]], uint2 tid [[thread_position_in_threadgroup]]) {
        threadgroup half4 tgSmall[28 * 44];
        threadgroup half4 tgLarge[28 * 44];
        threadgroup float4 tgInnovS[2 * 44];
        threadgroup float4 tgInnovL[2 * 44];
        threadgroup float tgLuma[20 * 20];
        threadgroup float tgHBlur[8 * 20];

        uint linear = tid.y * 8u + tid.x;
        int2 tileOrigin = int2(tgid) * 8;
        int2 tileEnd = min(tileOrigin + 8, p.outputSize);
        long2 outSz = long2(p.outputSize), fullSz = long2(p.full);
        int2 fineMin = int2((long2(tileOrigin) * fullSz) / outSz);
        int2 fineMax = int2((long2(tileEnd) * fullSz + outSz - 1) / outSz);
        int fineW = fineMax.x - fineMin.x;
        int fineH = fineMax.y - fineMin.y;
        int rows = fineH + 2 * p.radius;
        int innovW = fineW + 2 * p.radius;
        int baseX = fineMin.x + p.grainOrigin.x;
        int baseY = fineMin.y + p.grainOrigin.y - p.radius;

        for (int r0 = 0; r0 < rows; r0 += 2) {
            int rc = min(2, rows - r0);
            int totalInnov = rc * innovW;
            for (int idx = int(linear); idx < totalInnov; idx += 64) {
                int dr = idx / innovW;
                int dx = idx - dr * innovW;
                int2 c = int2(baseX + dx - p.radius, baseY + r0 + dr);
                tgInnovS[dr * 44 + dx] = float4(cloud_innovation(c, p.seed), 0.f);
                tgInnovL[dr * 44 + dx] = float4(cloud_innovation(c, p.seed ^ 0xc2b2ae35u), 0.f);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            int totalOut = rc * fineW;
            for (int idx = int(linear); idx < totalOut; idx += 64) {
                int dr = idx / fineW;
                int col = idx - dr * fineW;
                float3 a(0.f), b(0.f);
                int center = dr * 44 + col + p.radius;
                for (int i = -p.radius; i <= p.radius; i++) {
                    float2 w = tap[abs(i)];
                    a += w.x * tgInnovS[center + i].xyz;
                    b += w.y * tgInnovL[center + i].xyz;
                }
                int outIdx = (r0 + dr) * 28 + col;
                tgSmall[outIdx] = half4(half3(a), half(0));
                tgLarge[outIdx] = half4(half3(b), half(0));
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }

        float3 sharpenOffset(0.f);
        int r1 = int(print.sharpenRadius), r2 = int(print.scalingRadius);
        int sr = max(r1, r2);
        if (sr > 0 && sr <= 6) {
            float3 luma = float3(print.lumaR, print.lumaG, print.lumaB);
            int lumaW = 8 + 2 * sr;
            int totalLuma = lumaW * lumaW;
            int2 last = int2(dye.get_width() - 1, dye.get_height() - 1);
            for (int idx = int(linear); idx < totalLuma; idx += 64) {
                int ly = idx / lumaW;
                int lx = idx - ly * lumaW;
                uint2 loc = uint2(clamp(tileOrigin + int2(lx - sr, ly - sr), int2(0), last));
                tgLuma[idx] = dot(luma, dye.read(loc).rgb);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            float center = tgLuma[(int(tid.y) + sr) * lumaW + (int(tid.x) + sr)];
            float sensor = center;
            if (r1 > 0) {
                int hRows = 8 + 2 * r1;
                for (int idx = int(linear); idx < hRows * 8; idx += 64) {
                    int hy = idx >> 3;
                    int hx = idx & 7;
                    int srcY = hy + (sr - r1);
                    float s = 0.f;
                    for (int x = -r1; x <= r1; x++) { s += sharpWeights[x + r1] * tgLuma[srcY * lumaW + (hx + sr + x)]; }
                    tgHBlur[idx] = s;
                }
                threadgroup_barrier(mem_flags::mem_threadgroup);
                sensor = 0.f;
                for (int y = -r1; y <= r1; y++) { sensor += sharpWeights[y + r1] * tgHBlur[(int(tid.y) + r1 + y) * 8 + int(tid.x)]; }
            }
            float scaling = center;
            if (r2 > 0) {
                threadgroup_barrier(mem_flags::mem_threadgroup);
                constant float *sw2 = sharpWeights + 2 * r1 + 1;
                int hRows = 8 + 2 * r2;
                for (int idx = int(linear); idx < hRows * 8; idx += 64) {
                    int hy = idx >> 3;
                    int hx = idx & 7;
                    int srcY = hy + (sr - r2);
                    float s = 0.f;
                    for (int x = -r2; x <= r2; x++) { s += sw2[x + r2] * tgLuma[srcY * lumaW + (hx + sr + x)]; }
                    tgHBlur[idx] = s;
                }
                threadgroup_barrier(mem_flags::mem_threadgroup);
                scaling = 0.f;
                for (int y = -r2; y <= r2; y++) { scaling += sw2[y + r2] * tgHBlur[(int(tid.y) + r2 + y) * 8 + int(tid.x)]; }
            }
            float detail = print.sharpenAmount * (center - sensor) + print.scalingAmount * (center - scaling);
            float squared = detail * detail;
            sharpenOffset = float3(detail * squared / max(squared + print.sharpenThreshold * print.sharpenThreshold, 1e-20f));
        }

        int2 id = tileOrigin + int2(tid);
        if (id.x >= p.outputSize.x || id.y >= p.outputSize.y) return;
        float4 pixel = dye.read(uint2(id));
        float3 offset = float3(print.offsetR, print.offsetG, print.offsetB) + sharpenOffset;
        if (sr > 6) {
            float3 luma = float3(print.lumaR, print.lumaG, print.lumaB);
            float center = dot(pixel.rgb, luma);
            float sensor = r1 > 0 ? cloud_blurred_luma(dye, id, r1, luma, sharpWeights) : center;
            float scaling = r2 > 0 ? cloud_blurred_luma(dye, id, r2, luma, sharpWeights + 2 * r1 + 1) : center;
            float detail = print.sharpenAmount * (center - sensor) + print.scalingAmount * (center - scaling);
            float squared = detail * detail;
            offset += detail * squared / max(squared + print.sharpenThreshold * print.sharpenThreshold, 1e-20f);
        }
        if (p.toned) offset += print_tone_amounts(half4(pixel), tone, info);

        float3 sigma, share;
        for (int c = 0; c < 3; c++) {
            float x = saturate(pixel[c]) * 255.f; int i = min(int(x), 254);
            sigma[c] = mix(grain[i][c], grain[i + 1][c], x - i) * p.amount;
            share[c] = mix(grain[i].w, grain[i + 1].w, x - i);
        }
        float3 f = sqrt(share) * p.ratios.x, g = sqrt(1.f - share) * p.ratios.y;
        float3 rms = sqrt(f * f + g * g);
        float3 invRms = 1.f / max(rms, 1e-12f);
        float3 sigmaRms = sigma * rms;

        long2 l = long2(id) * fullSz, r = l + fullSz;
        int2 lo = int2(l / outSz), hi = int2((r + outSz - 1) / outSz);
        float3 rgb(0.f);
        float2 invFull = 1.f / float2(p.full);
        for (int y = lo.y; y < hi.y; y++) {
            int ty = y - fineMin.y + p.radius;
            for (int x = lo.x; x < hi.x; x++) {
                int tx = x - fineMin.x;
                float3 za(0.f), zb(0.f);
                for (int i = -p.radius; i <= p.radius; i++) {
                    float2 w = tap[abs(i)];
                    int idx = (ty + i) * 28 + tx;
                    za += w.x * float3(tgSmall[idx].xyz);
                    zb += w.y * float3(tgLarge[idx].xyz);
                }
                float3 z = (f * za + g * zb) * invRms, amount;
                for (int c = 0; c < 3; c++) amount[c] = cloud_positive_fast(pixel[c], sigmaRms[c], z[c], qlut);
                float3 d = saturate(amount + offset);
                float3 light = paper_light(unit_lut_domain(d, print.domainMin.xyz, print.domainMax.xyz), lut, print);
                long2 cell = long2(x, y);
                long2 overlap = min((cell + 1) * outSz, r) - max(cell * outSz, l);
                float2 weight = float2(overlap) * invFull;
                rgb += light * (weight.x * weight.y);
            }
        }
        half3 stored = print_storage(tone_curves(manual_print(presence_print(rgb, presence), manual), curves, cp), cp);
        out.write(float4(float3(stored), p.toned ? 1.f : pixel.a), uint2(id));
    }

    kernel void cloud_print_fine_reduce(texture2d<float,access::read> dye [[texture(0)]],
                                        texture2d<float,access::write> out [[texture(1)]],
                                        texture3d<half,access::read> lut [[texture(2)]],
                                        texture2d<float,access::read> curves [[texture(3)]],
                                        texture2d<float,access::read> qlut [[texture(4)]],
                                        constant CloudBrick &p [[buffer(0)]], device const float2 *tap [[buffer(1)]],
                                        device const float4 *grain [[buffer(2)]], constant PrintParams &print [[buffer(3)]],
                                        constant ManualCurveParameters &manual [[buffer(4)]], constant ToneCurveParameters &cp [[buffer(5)]],
                                        constant PresencePrintParameters &presence [[buffer(6)]], constant float4 *tone [[buffer(7)]],
                                        constant PrintToneTableInfo &info [[buffer(8)]], constant float *sharpWeights [[buffer(9)]],
                                        uint2 tgid [[threadgroup_position_in_grid]], uint2 tid [[thread_position_in_threadgroup]],
                                        uint simdId [[simdgroup_index_in_threadgroup]], uint laneId [[thread_index_in_simdgroup]],
                                        uint simdCount [[simdgroups_per_threadgroup]]) {
        threadgroup half4 tgSmall[16 * 48];
        threadgroup half4 tgLarge[16 * 48];
        threadgroup float4 tgInnovS[4 * 48];
        threadgroup float4 tgInnovL[4 * 48];
        threadgroup float4 tgPixel[4];
        threadgroup float3 tgOffset[4];
        threadgroup float3 tgSigmaRms[4];
        threadgroup float3 tgF[4];
        threadgroup float3 tgG[4];
        threadgroup float3 tgInvRms[4];
        threadgroup long2 tgL[4];
        threadgroup long2 tgR[4];
        threadgroup int2 tgLo[4];
        threadgroup int2 tgHi[4];
        threadgroup float3 tgReduce[32 * 4];

        uint linear = tid.y * 16u + tid.x;
        int tileSide = p.tileWidth;
        int2 tileOrigin = int2(tgid) * tileSide;
        int2 tileEnd = min(tileOrigin + tileSide, p.outputSize);
        int countX = tileEnd.x - tileOrigin.x;
        int countY = tileEnd.y - tileOrigin.y;
        int nPix = countX * countY;
        long2 outSz = long2(p.outputSize), fullSz = long2(p.full);

        if (int(linear) < nPix) {
            int k = int(linear);
            int2 id = tileOrigin + int2(k % countX, k / countX);
            float4 pixel = dye.read(uint2(id));
            float3 offset = float3(print.offsetR, print.offsetG, print.offsetB);
            if (print.sharpenRadius || print.scalingRadius) {
                float3 luma = float3(print.lumaR, print.lumaG, print.lumaB);
                float center = dot(pixel.rgb, luma);
                int r = int(print.sharpenRadius);
                float sensor = r > 0 ? cloud_blurred_luma(dye, id, r, luma, sharpWeights) : center;
                float scaling = print.scalingRadius > 0 ? cloud_blurred_luma(dye, id, int(print.scalingRadius), luma, sharpWeights + 2 * r + 1) : center;
                float detail = print.sharpenAmount * (center - sensor) + print.scalingAmount * (center - scaling);
                float squared = detail * detail;
                offset += detail * squared / max(squared + print.sharpenThreshold * print.sharpenThreshold, 1e-20f);
            }
            if (p.toned) offset += print_tone_amounts(half4(pixel), tone, info);
            float3 sigma, share;
            for (int c = 0; c < 3; c++) {
                float x = saturate(pixel[c]) * 255.f; int i = min(int(x), 254);
                sigma[c] = mix(grain[i][c], grain[i + 1][c], x - i) * p.amount;
                share[c] = mix(grain[i].w, grain[i + 1].w, x - i);
            }
            float3 f = sqrt(share) * p.ratios.x, g = sqrt(1.f - share) * p.ratios.y;
            float3 rms = sqrt(f * f + g * g);
            long2 l = long2(id) * fullSz, r = l + fullSz;
            tgPixel[k] = pixel;
            tgOffset[k] = offset;
            tgSigmaRms[k] = sigma * rms;
            tgF[k] = f;
            tgG[k] = g;
            tgInvRms[k] = 1.f / max(rms, 1e-12f);
            tgL[k] = l;
            tgR[k] = r;
            tgLo[k] = int2(l / outSz);
            tgHi[k] = int2((r + outSz - 1) / outSz);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        int2 fineMin = int2((long2(tileOrigin) * fullSz) / outSz);
        int2 fineMax = int2((long2(tileEnd) * fullSz + outSz - 1) / outSz);
        float3 acc[4] = { float3(0.f), float3(0.f), float3(0.f), float3(0.f) };
        float2 invFull = 1.f / float2(p.full);

        for (int fy0 = fineMin.y; fy0 < fineMax.y; fy0 += 16) {
            int chunkH = min(16, fineMax.y - fy0);
            int rows = chunkH + 2 * p.radius;
            for (int fx0 = fineMin.x; fx0 < fineMax.x; fx0 += 16) {
                int chunkW = min(16, fineMax.x - fx0);
                int innovW = chunkW + 2 * p.radius;
                int baseX = fx0 + p.grainOrigin.x;
                int baseY = fy0 + p.grainOrigin.y - p.radius;
                for (int r0 = 0; r0 < rows; r0 += 4) {
                    int rc = min(4, rows - r0);
                    int totalInnov = rc * innovW;
                    if (int(linear) < totalInnov) {
                        int dr = int(linear) / innovW;
                        int dx = int(linear) - dr * innovW;
                        int2 c = int2(baseX + dx - p.radius, baseY + r0 + dr);
                        tgInnovS[dr * 48 + dx] = float4(cloud_innovation(c, p.seed), 0.f);
                        tgInnovL[dr * 48 + dx] = float4(cloud_innovation(c, p.seed ^ 0xc2b2ae35u), 0.f);
                    }
                    threadgroup_barrier(mem_flags::mem_threadgroup);
                    if (int(linear) < rc * chunkW) {
                        int dr = int(linear) / chunkW;
                        int col = int(linear) - dr * chunkW;
                        float3 a(0.f), b(0.f);
                        int center = dr * 48 + col + p.radius;
                        for (int i = -p.radius; i <= p.radius; i++) {
                            float2 w = tap[abs(i)];
                            a += w.x * tgInnovS[center + i].xyz;
                            b += w.y * tgInnovL[center + i].xyz;
                        }
                        int outIdx = (r0 + dr) * 16 + col;
                        tgSmall[outIdx] = half4(half3(a), half(0));
                        tgLarge[outIdx] = half4(half3(b), half(0));
                    }
                    threadgroup_barrier(mem_flags::mem_threadgroup);
                }

                if (int(tid.x) < chunkW && int(tid.y) < chunkH) {
                    int2 cell = int2(fx0 + int(tid.x), fy0 + int(tid.y));
                    float3 za(0.f), zb(0.f);
                    int baseRow = int(tid.y) + p.radius;
                    for (int i = -p.radius; i <= p.radius; i++) {
                        float2 w = tap[abs(i)];
                        int idx = (baseRow + i) * 16 + int(tid.x);
                        za += w.x * float3(tgSmall[idx].xyz);
                        zb += w.y * float3(tgLarge[idx].xyz);
                    }
                    long2 lcell = long2(cell);
                    for (int k = 0; k < nPix; k++) {
                        if (cell.x >= tgLo[k].x && cell.x < tgHi[k].x && cell.y >= tgLo[k].y && cell.y < tgHi[k].y) {
                            float3 z = (tgF[k] * za + tgG[k] * zb) * tgInvRms[k], amount;
                            float4 px = tgPixel[k];
                            float3 sr = tgSigmaRms[k];
                            for (int c = 0; c < 3; c++) amount[c] = cloud_positive_fast(px[c], sr[c], z[c], qlut);
                            float3 d = saturate(amount + tgOffset[k]);
                            float3 light = paper_light(unit_lut_domain(d, print.domainMin.xyz, print.domainMax.xyz), lut, print);
                            long2 overlap = min((lcell + 1) * outSz, tgR[k]) - max(lcell * outSz, tgL[k]);
                            float2 weight = float2(overlap) * invFull;
                            acc[k] += light * (weight.x * weight.y);
                        }
                    }
                }
                threadgroup_barrier(mem_flags::mem_threadgroup);
            }
        }

        for (int k = 0; k < nPix; k++) {
            float3 s = simd_sum(acc[k]);
            if (laneId == 0u) tgReduce[simdId * 4u + uint(k)] = s;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        if (int(linear) < nPix) {
            int k = int(linear);
            float3 rgb(0.f);
            for (uint g = 0u; g < simdCount; g++) rgb += tgReduce[g * 4u + uint(k)];
            half3 stored = print_storage(tone_curves(manual_print(presence_print(rgb, presence), manual), curves, cp), cp);
            int2 id = tileOrigin + int2(k % countX, k / countX);
            out.write(float4(float3(stored), p.toned ? 1.f : tgPixel[k].a), uint2(id));
        }
    }


    // `cloud_print_output_tile` and `cloud_print_fine_reduce` finding a pixel's fine cells in 32-bit integers, for a frame whose
    // products of a fine and an output position fit in them: the same quotients, without the 64-bit divisions.
    kernel void cloud_print_output_tile_narrow(texture2d<float,access::read> dye [[texture(0)]],
                                        texture2d<float,access::write> out [[texture(1)]],
                                        texture3d<half,access::read> lut [[texture(2)]],
                                        texture2d<float,access::read> curves [[texture(3)]],
                                        texture2d<float,access::read> qlut [[texture(4)]],
                                        constant CloudBrick &p [[buffer(0)]], device const float2 *tap [[buffer(1)]],
                                        device const float4 *grain [[buffer(2)]], constant PrintParams &print [[buffer(3)]],
                                        constant ManualCurveParameters &manual [[buffer(4)]], constant ToneCurveParameters &cp [[buffer(5)]],
                                        constant PresencePrintParameters &presence [[buffer(6)]], constant float4 *tone [[buffer(7)]],
                                        constant PrintToneTableInfo &info [[buffer(8)]], constant float *sharpWeights [[buffer(9)]],
                                        uint2 tgid [[threadgroup_position_in_grid]], uint2 tid [[thread_position_in_threadgroup]]) {
        threadgroup half4 tgSmall[28 * 44];
        threadgroup half4 tgLarge[28 * 44];
        threadgroup float4 tgInnovS[2 * 44];
        threadgroup float4 tgInnovL[2 * 44];
        threadgroup float tgLuma[20 * 20];
        threadgroup float tgHBlur[8 * 20];

        uint linear = tid.y * 8u + tid.x;
        int2 tileOrigin = int2(tgid) * 8;
        int2 tileEnd = min(tileOrigin + 8, p.outputSize);
        int2 outSz = p.outputSize, fullSz = p.full;
        int2 fineMin = (tileOrigin * fullSz) / outSz;
        int2 fineMax = (tileEnd * fullSz + outSz - 1) / outSz;
        int fineW = fineMax.x - fineMin.x;
        int fineH = fineMax.y - fineMin.y;
        int rows = fineH + 2 * p.radius;
        int innovW = fineW + 2 * p.radius;
        int baseX = fineMin.x + p.grainOrigin.x;
        int baseY = fineMin.y + p.grainOrigin.y - p.radius;

        for (int r0 = 0; r0 < rows; r0 += 2) {
            int rc = min(2, rows - r0);
            int totalInnov = rc * innovW;
            for (int idx = int(linear); idx < totalInnov; idx += 64) {
                int dr = idx / innovW;
                int dx = idx - dr * innovW;
                int2 c = int2(baseX + dx - p.radius, baseY + r0 + dr);
                tgInnovS[dr * 44 + dx] = float4(cloud_innovation(c, p.seed), 0.f);
                tgInnovL[dr * 44 + dx] = float4(cloud_innovation(c, p.seed ^ 0xc2b2ae35u), 0.f);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            int totalOut = rc * fineW;
            for (int idx = int(linear); idx < totalOut; idx += 64) {
                int dr = idx / fineW;
                int col = idx - dr * fineW;
                float3 a(0.f), b(0.f);
                int center = dr * 44 + col + p.radius;
                for (int i = -p.radius; i <= p.radius; i++) {
                    float2 w = tap[abs(i)];
                    a += w.x * tgInnovS[center + i].xyz;
                    b += w.y * tgInnovL[center + i].xyz;
                }
                int outIdx = (r0 + dr) * 28 + col;
                tgSmall[outIdx] = half4(half3(a), half(0));
                tgLarge[outIdx] = half4(half3(b), half(0));
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }

        float3 sharpenOffset(0.f);
        int r1 = int(print.sharpenRadius), r2 = int(print.scalingRadius);
        int sr = max(r1, r2);
        if (sr > 0 && sr <= 6) {
            float3 luma = float3(print.lumaR, print.lumaG, print.lumaB);
            int lumaW = 8 + 2 * sr;
            int totalLuma = lumaW * lumaW;
            int2 last = int2(dye.get_width() - 1, dye.get_height() - 1);
            for (int idx = int(linear); idx < totalLuma; idx += 64) {
                int ly = idx / lumaW;
                int lx = idx - ly * lumaW;
                uint2 loc = uint2(clamp(tileOrigin + int2(lx - sr, ly - sr), int2(0), last));
                tgLuma[idx] = dot(luma, dye.read(loc).rgb);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            float center = tgLuma[(int(tid.y) + sr) * lumaW + (int(tid.x) + sr)];
            float sensor = center;
            if (r1 > 0) {
                int hRows = 8 + 2 * r1;
                for (int idx = int(linear); idx < hRows * 8; idx += 64) {
                    int hy = idx >> 3;
                    int hx = idx & 7;
                    int srcY = hy + (sr - r1);
                    float s = 0.f;
                    for (int x = -r1; x <= r1; x++) { s += sharpWeights[x + r1] * tgLuma[srcY * lumaW + (hx + sr + x)]; }
                    tgHBlur[idx] = s;
                }
                threadgroup_barrier(mem_flags::mem_threadgroup);
                sensor = 0.f;
                for (int y = -r1; y <= r1; y++) { sensor += sharpWeights[y + r1] * tgHBlur[(int(tid.y) + r1 + y) * 8 + int(tid.x)]; }
            }
            float scaling = center;
            if (r2 > 0) {
                threadgroup_barrier(mem_flags::mem_threadgroup);
                constant float *sw2 = sharpWeights + 2 * r1 + 1;
                int hRows = 8 + 2 * r2;
                for (int idx = int(linear); idx < hRows * 8; idx += 64) {
                    int hy = idx >> 3;
                    int hx = idx & 7;
                    int srcY = hy + (sr - r2);
                    float s = 0.f;
                    for (int x = -r2; x <= r2; x++) { s += sw2[x + r2] * tgLuma[srcY * lumaW + (hx + sr + x)]; }
                    tgHBlur[idx] = s;
                }
                threadgroup_barrier(mem_flags::mem_threadgroup);
                scaling = 0.f;
                for (int y = -r2; y <= r2; y++) { scaling += sw2[y + r2] * tgHBlur[(int(tid.y) + r2 + y) * 8 + int(tid.x)]; }
            }
            float detail = print.sharpenAmount * (center - sensor) + print.scalingAmount * (center - scaling);
            float squared = detail * detail;
            sharpenOffset = float3(detail * squared / max(squared + print.sharpenThreshold * print.sharpenThreshold, 1e-20f));
        }

        int2 id = tileOrigin + int2(tid);
        if (id.x >= p.outputSize.x || id.y >= p.outputSize.y) return;
        float4 pixel = dye.read(uint2(id));
        float3 offset = float3(print.offsetR, print.offsetG, print.offsetB) + sharpenOffset;
        if (sr > 6) {
            float3 luma = float3(print.lumaR, print.lumaG, print.lumaB);
            float center = dot(pixel.rgb, luma);
            float sensor = r1 > 0 ? cloud_blurred_luma(dye, id, r1, luma, sharpWeights) : center;
            float scaling = r2 > 0 ? cloud_blurred_luma(dye, id, r2, luma, sharpWeights + 2 * r1 + 1) : center;
            float detail = print.sharpenAmount * (center - sensor) + print.scalingAmount * (center - scaling);
            float squared = detail * detail;
            offset += detail * squared / max(squared + print.sharpenThreshold * print.sharpenThreshold, 1e-20f);
        }
        if (p.toned) offset += print_tone_amounts(half4(pixel), tone, info);

        float3 sigma, share;
        for (int c = 0; c < 3; c++) {
            float x = saturate(pixel[c]) * 255.f; int i = min(int(x), 254);
            sigma[c] = mix(grain[i][c], grain[i + 1][c], x - i) * p.amount;
            share[c] = mix(grain[i].w, grain[i + 1].w, x - i);
        }
        float3 f = sqrt(share) * p.ratios.x, g = sqrt(1.f - share) * p.ratios.y;
        float3 rms = sqrt(f * f + g * g);
        float3 invRms = 1.f / max(rms, 1e-12f);
        float3 sigmaRms = sigma * rms;

        int2 l = id * fullSz, r = l + fullSz;
        int2 lo = int2(l / outSz), hi = int2((r + outSz - 1) / outSz);
        float3 rgb(0.f);
        float2 invFull = 1.f / float2(p.full);
        for (int y = lo.y; y < hi.y; y++) {
            int ty = y - fineMin.y + p.radius;
            for (int x = lo.x; x < hi.x; x++) {
                int tx = x - fineMin.x;
                float3 za(0.f), zb(0.f);
                for (int i = -p.radius; i <= p.radius; i++) {
                    float2 w = tap[abs(i)];
                    int idx = (ty + i) * 28 + tx;
                    za += w.x * float3(tgSmall[idx].xyz);
                    zb += w.y * float3(tgLarge[idx].xyz);
                }
                float3 z = (f * za + g * zb) * invRms, amount;
                for (int c = 0; c < 3; c++) amount[c] = cloud_positive_fast(pixel[c], sigmaRms[c], z[c], qlut);
                float3 d = saturate(amount + offset);
                float3 light = paper_light(unit_lut_domain(d, print.domainMin.xyz, print.domainMax.xyz), lut, print);
                int2 cell = int2(x, y);
                int2 overlap = min((cell + 1) * outSz, r) - max(cell * outSz, l);
                float2 weight = float2(overlap) * invFull;
                rgb += light * (weight.x * weight.y);
            }
        }
        half3 stored = print_storage(tone_curves(manual_print(presence_print(rgb, presence), manual), curves, cp), cp);
        out.write(float4(float3(stored), p.toned ? 1.f : pixel.a), uint2(id));
    }
    kernel void cloud_print_fine_reduce_narrow(texture2d<float,access::read> dye [[texture(0)]],
                                        texture2d<float,access::write> out [[texture(1)]],
                                        texture3d<half,access::read> lut [[texture(2)]],
                                        texture2d<float,access::read> curves [[texture(3)]],
                                        texture2d<float,access::read> qlut [[texture(4)]],
                                        constant CloudBrick &p [[buffer(0)]], device const float2 *tap [[buffer(1)]],
                                        device const float4 *grain [[buffer(2)]], constant PrintParams &print [[buffer(3)]],
                                        constant ManualCurveParameters &manual [[buffer(4)]], constant ToneCurveParameters &cp [[buffer(5)]],
                                        constant PresencePrintParameters &presence [[buffer(6)]], constant float4 *tone [[buffer(7)]],
                                        constant PrintToneTableInfo &info [[buffer(8)]], constant float *sharpWeights [[buffer(9)]],
                                        uint2 tgid [[threadgroup_position_in_grid]], uint2 tid [[thread_position_in_threadgroup]],
                                        uint simdId [[simdgroup_index_in_threadgroup]], uint laneId [[thread_index_in_simdgroup]],
                                        uint simdCount [[simdgroups_per_threadgroup]]) {
        threadgroup half4 tgSmall[16 * 48];
        threadgroup half4 tgLarge[16 * 48];
        threadgroup float4 tgInnovS[4 * 48];
        threadgroup float4 tgInnovL[4 * 48];
        threadgroup float4 tgPixel[4];
        threadgroup float3 tgOffset[4];
        threadgroup float3 tgSigmaRms[4];
        threadgroup float3 tgF[4];
        threadgroup float3 tgG[4];
        threadgroup float3 tgInvRms[4];
        threadgroup int2 tgL[4];
        threadgroup int2 tgR[4];
        threadgroup int2 tgLo[4];
        threadgroup int2 tgHi[4];
        threadgroup float3 tgReduce[32 * 4];

        uint linear = tid.y * 16u + tid.x;
        int tileSide = p.tileWidth;
        int2 tileOrigin = int2(tgid) * tileSide;
        int2 tileEnd = min(tileOrigin + tileSide, p.outputSize);
        int countX = tileEnd.x - tileOrigin.x;
        int countY = tileEnd.y - tileOrigin.y;
        int nPix = countX * countY;
        int2 outSz = p.outputSize, fullSz = p.full;

        if (int(linear) < nPix) {
            int k = int(linear);
            int2 id = tileOrigin + int2(k % countX, k / countX);
            float4 pixel = dye.read(uint2(id));
            float3 offset = float3(print.offsetR, print.offsetG, print.offsetB);
            if (print.sharpenRadius || print.scalingRadius) {
                float3 luma = float3(print.lumaR, print.lumaG, print.lumaB);
                float center = dot(pixel.rgb, luma);
                int r = int(print.sharpenRadius);
                float sensor = r > 0 ? cloud_blurred_luma(dye, id, r, luma, sharpWeights) : center;
                float scaling = print.scalingRadius > 0 ? cloud_blurred_luma(dye, id, int(print.scalingRadius), luma, sharpWeights + 2 * r + 1) : center;
                float detail = print.sharpenAmount * (center - sensor) + print.scalingAmount * (center - scaling);
                float squared = detail * detail;
                offset += detail * squared / max(squared + print.sharpenThreshold * print.sharpenThreshold, 1e-20f);
            }
            if (p.toned) offset += print_tone_amounts(half4(pixel), tone, info);
            float3 sigma, share;
            for (int c = 0; c < 3; c++) {
                float x = saturate(pixel[c]) * 255.f; int i = min(int(x), 254);
                sigma[c] = mix(grain[i][c], grain[i + 1][c], x - i) * p.amount;
                share[c] = mix(grain[i].w, grain[i + 1].w, x - i);
            }
            float3 f = sqrt(share) * p.ratios.x, g = sqrt(1.f - share) * p.ratios.y;
            float3 rms = sqrt(f * f + g * g);
            int2 l = id * fullSz, r = l + fullSz;
            tgPixel[k] = pixel;
            tgOffset[k] = offset;
            tgSigmaRms[k] = sigma * rms;
            tgF[k] = f;
            tgG[k] = g;
            tgInvRms[k] = 1.f / max(rms, 1e-12f);
            tgL[k] = l;
            tgR[k] = r;
            tgLo[k] = int2(l / outSz);
            tgHi[k] = int2((r + outSz - 1) / outSz);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        int2 fineMin = (tileOrigin * fullSz) / outSz;
        int2 fineMax = (tileEnd * fullSz + outSz - 1) / outSz;
        float3 acc[4] = { float3(0.f), float3(0.f), float3(0.f), float3(0.f) };
        float2 invFull = 1.f / float2(p.full);

        for (int fy0 = fineMin.y; fy0 < fineMax.y; fy0 += 16) {
            int chunkH = min(16, fineMax.y - fy0);
            int rows = chunkH + 2 * p.radius;
            for (int fx0 = fineMin.x; fx0 < fineMax.x; fx0 += 16) {
                int chunkW = min(16, fineMax.x - fx0);
                int innovW = chunkW + 2 * p.radius;
                int baseX = fx0 + p.grainOrigin.x;
                int baseY = fy0 + p.grainOrigin.y - p.radius;
                for (int r0 = 0; r0 < rows; r0 += 4) {
                    int rc = min(4, rows - r0);
                    int totalInnov = rc * innovW;
                    if (int(linear) < totalInnov) {
                        int dr = int(linear) / innovW;
                        int dx = int(linear) - dr * innovW;
                        int2 c = int2(baseX + dx - p.radius, baseY + r0 + dr);
                        tgInnovS[dr * 48 + dx] = float4(cloud_innovation(c, p.seed), 0.f);
                        tgInnovL[dr * 48 + dx] = float4(cloud_innovation(c, p.seed ^ 0xc2b2ae35u), 0.f);
                    }
                    threadgroup_barrier(mem_flags::mem_threadgroup);
                    if (int(linear) < rc * chunkW) {
                        int dr = int(linear) / chunkW;
                        int col = int(linear) - dr * chunkW;
                        float3 a(0.f), b(0.f);
                        int center = dr * 48 + col + p.radius;
                        for (int i = -p.radius; i <= p.radius; i++) {
                            float2 w = tap[abs(i)];
                            a += w.x * tgInnovS[center + i].xyz;
                            b += w.y * tgInnovL[center + i].xyz;
                        }
                        int outIdx = (r0 + dr) * 16 + col;
                        tgSmall[outIdx] = half4(half3(a), half(0));
                        tgLarge[outIdx] = half4(half3(b), half(0));
                    }
                    threadgroup_barrier(mem_flags::mem_threadgroup);
                }

                if (int(tid.x) < chunkW && int(tid.y) < chunkH) {
                    int2 cell = int2(fx0 + int(tid.x), fy0 + int(tid.y));
                    float3 za(0.f), zb(0.f);
                    int baseRow = int(tid.y) + p.radius;
                    for (int i = -p.radius; i <= p.radius; i++) {
                        float2 w = tap[abs(i)];
                        int idx = (baseRow + i) * 16 + int(tid.x);
                        za += w.x * float3(tgSmall[idx].xyz);
                        zb += w.y * float3(tgLarge[idx].xyz);
                    }
                    int2 lcell = cell;
                    for (int k = 0; k < nPix; k++) {
                        if (cell.x >= tgLo[k].x && cell.x < tgHi[k].x && cell.y >= tgLo[k].y && cell.y < tgHi[k].y) {
                            float3 z = (tgF[k] * za + tgG[k] * zb) * tgInvRms[k], amount;
                            float4 px = tgPixel[k];
                            float3 sr = tgSigmaRms[k];
                            for (int c = 0; c < 3; c++) amount[c] = cloud_positive_fast(px[c], sr[c], z[c], qlut);
                            float3 d = saturate(amount + tgOffset[k]);
                            float3 light = paper_light(unit_lut_domain(d, print.domainMin.xyz, print.domainMax.xyz), lut, print);
                            int2 overlap = min((lcell + 1) * outSz, tgR[k]) - max(lcell * outSz, tgL[k]);
                            float2 weight = float2(overlap) * invFull;
                            acc[k] += light * (weight.x * weight.y);
                        }
                    }
                }
                threadgroup_barrier(mem_flags::mem_threadgroup);
            }
        }

        for (int k = 0; k < nPix; k++) {
            float3 s = simd_sum(acc[k]);
            if (laneId == 0u) tgReduce[simdId * 4u + uint(k)] = s;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        if (int(linear) < nPix) {
            int k = int(linear);
            float3 rgb(0.f);
            for (uint g = 0u; g < simdCount; g++) rgb += tgReduce[g * 4u + uint(k)];
            half3 stored = print_storage(tone_curves(manual_print(presence_print(rgb, presence), manual), curves, cp), cp);
            int2 id = tileOrigin + int2(k % countX, k / countX);
            out.write(float4(float3(stored), p.toned ? 1.f : tgPixel[k].a), uint2(id));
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

    /// The strip grain's kernels (`DyeCloudPrint.Strips`), for a preview's renders that may hold strips and a develop's whole-frame
    /// renders. They are compiled in a library of their own (`cloudStripLibrary`, `CloudStripPipelines`), when a develop warms up or the
    /// first time a preview's render asks, so `shaderLibrary()`'s source does not change and a render without structural grain binds
    /// none of them.
    static let cloudStripKernels = """
    // The strips a structural print reads its grain from, a band of rows at a time, so each reference cell's innovations and
    // their blurs are made once rather than once for every tile that reads them, to the bit: `cloud_strip_horizontal` makes
    // the innovations of a run of cells and their horizontal blurs as the tiled kernels make them, held as half floats as
    // they hold them, `cloud_strip_vertical` their vertical blurs at each fine cell as the reduced kernels make them, and the
    // `cloud_strip_print_*` kernels are `cloud_print_native` and the narrow `cloud_print_output_tile` and
    // `cloud_print_fine_reduce` reading those in place of their own.
    struct CloudStripRows {
        int2 cellOrigin;
        int width, rows;
        int radius;
        uint seed;
    };
    struct CloudStrip {
        int firstRow, endRow, fineTop, unused;
    };

    kernel void cloud_strip_horizontal(texture2d<half,access::write> small [[texture(0)]],
                                       texture2d<half,access::write> large [[texture(1)]],
                                       constant CloudStripRows &s [[buffer(0)]], device const float2 *tap [[buffer(1)]],
                                       uint2 tgid [[threadgroup_position_in_grid]], uint tid [[thread_index_in_threadgroup]]) {
        threadgroup float4 tgInnovS[256];
        threadgroup float4 tgInnovL[256];
        int span = 256 - 2 * s.radius;
        int x0 = int(tgid.x) * span, row = int(tgid.y);
        int2 c = s.cellOrigin + int2(x0 - s.radius + int(tid), row);
        tgInnovS[tid] = float4(cloud_innovation(c, s.seed), 0.f);
        tgInnovL[tid] = float4(cloud_innovation(c, s.seed ^ 0xc2b2ae35u), 0.f);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        int col = int(tid);
        if (col >= span || x0 + col >= s.width) return;
        float3 a(0.f), b(0.f);
        int center = col + s.radius;
        for (int i = -s.radius; i <= s.radius; i++) {
            float2 w = tap[abs(i)];
            a += w.x * tgInnovS[center + i].xyz;
            b += w.y * tgInnovL[center + i].xyz;
        }
        small.write(half4(half3(a), half(0)), uint2(x0 + col, row));
        large.write(half4(half3(b), half(0)), uint2(x0 + col, row));
    }

    kernel void cloud_strip_vertical(texture2d<half,access::read> small [[texture(0)]],
                                     texture2d<half,access::read> large [[texture(1)]],
                                     texture2d<float,access::write> stripA [[texture(2)]],
                                     texture2d<float,access::write> stripB [[texture(3)]],
                                     constant CloudStripRows &s [[buffer(0)]], device const float2 *tap [[buffer(1)]],
                                     uint2 id [[thread_position_in_grid]]) {
        if (int(id.x) >= s.width || int(id.y) >= s.rows) return;
        float3 za(0.f), zb(0.f);
        for (int i = -s.radius; i <= s.radius; i++) {
            float2 w = tap[abs(i)];
            uint2 at = uint2(id.x, int(id.y) + s.radius + i);
            za += w.x * float3(small.read(at).xyz);
            zb += w.y * float3(large.read(at).xyz);
        }
        stripA.write(float4(za, 0.f), id);
        stripB.write(float4(zb, 0.f), id);
    }

    kernel void cloud_strip_print_native(texture2d<float,access::read> dye [[texture(0)]],
                                   texture2d<float,access::write> out [[texture(1)]],
                                   texture3d<half,access::read> lut [[texture(2)]],
                                   texture2d<float,access::read> curves [[texture(3)]],
                                   texture2d<float,access::read> qlut [[texture(4)]],
                                   constant CloudBrick &p [[buffer(0)]], device const float2 *tap [[buffer(1)]],
                                   device const float4 *grain [[buffer(2)]], constant PrintParams &print [[buffer(3)]],
                                   constant ManualCurveParameters &manual [[buffer(4)]], constant ToneCurveParameters &cp [[buffer(5)]],
                                   constant PresencePrintParameters &presence [[buffer(6)]], constant float4 *tone [[buffer(7)]],
                                   constant PrintToneTableInfo &info [[buffer(8)]], constant float *sharpWeights [[buffer(9)]],
                                   texture2d<half,access::read> stripSmall [[texture(5)]],
                                   texture2d<half,access::read> stripLarge [[texture(6)]], constant CloudStrip &s [[buffer(10)]],
                                   uint2 tgid [[threadgroup_position_in_grid]], uint2 tid [[thread_position_in_threadgroup]]) {
        threadgroup float tgLuma[28 * 28];
        threadgroup float tgHBlur[16 * 28];

        uint linear = tid.y * 16u + tid.x;
        int2 tileOrigin = int2(tgid) * 16 + int2(0, s.firstRow);
        int2 id = tileOrigin + int2(tid);
        float3 sharpenOffset(0.f);
        int r1 = int(print.sharpenRadius), r2 = int(print.scalingRadius);
        int sr = max(r1, r2);
        if (sr > 0 && sr <= 6) {
            float3 luma = float3(print.lumaR, print.lumaG, print.lumaB);
            int lumaW = 16 + 2 * sr;
            int totalLuma = lumaW * lumaW;
            int2 last = int2(dye.get_width() - 1, dye.get_height() - 1);
            for (int idx = int(linear); idx < totalLuma; idx += 256) {
                int ly = idx / lumaW;
                int lx = idx - ly * lumaW;
                uint2 loc = uint2(clamp(tileOrigin + int2(lx - sr, ly - sr), int2(0), last));
                tgLuma[idx] = dot(luma, dye.read(loc).rgb);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            float center = tgLuma[(int(tid.y) + sr) * lumaW + (int(tid.x) + sr)];
            float sensor = center;
            if (r1 > 0) {
                int hRows = 16 + 2 * r1;
                for (int idx = int(linear); idx < hRows * 16; idx += 256) {
                    int hy = idx >> 4;
                    int hx = idx & 15;
                    int srcY = hy + (sr - r1);
                    float s = 0.f;
                    for (int x = -r1; x <= r1; x++) { s += sharpWeights[x + r1] * tgLuma[srcY * lumaW + (hx + sr + x)]; }
                    tgHBlur[idx] = s;
                }
                threadgroup_barrier(mem_flags::mem_threadgroup);
                sensor = 0.f;
                for (int y = -r1; y <= r1; y++) { sensor += sharpWeights[y + r1] * tgHBlur[(int(tid.y) + r1 + y) * 16 + int(tid.x)]; }
            }
            float scaling = center;
            if (r2 > 0) {
                threadgroup_barrier(mem_flags::mem_threadgroup);
                constant float *sw2 = sharpWeights + 2 * r1 + 1;
                int hRows = 16 + 2 * r2;
                for (int idx = int(linear); idx < hRows * 16; idx += 256) {
                    int hy = idx >> 4;
                    int hx = idx & 15;
                    int srcY = hy + (sr - r2);
                    float s = 0.f;
                    for (int x = -r2; x <= r2; x++) { s += sw2[x + r2] * tgLuma[srcY * lumaW + (hx + sr + x)]; }
                    tgHBlur[idx] = s;
                }
                threadgroup_barrier(mem_flags::mem_threadgroup);
                scaling = 0.f;
                for (int y = -r2; y <= r2; y++) { scaling += sw2[y + r2] * tgHBlur[(int(tid.y) + r2 + y) * 16 + int(tid.x)]; }
            }
            float detail = print.sharpenAmount * (center - sensor) + print.scalingAmount * (center - scaling);
            float squared = detail * detail;
            sharpenOffset = float3(detail * squared / max(squared + print.sharpenThreshold * print.sharpenThreshold, 1e-20f));
        }

        if (id.x >= p.outputSize.x || id.y >= p.outputSize.y || id.y >= s.endRow) return;
        float4 pixel = dye.read(uint2(id));
        float3 offset = float3(print.offsetR, print.offsetG, print.offsetB) + sharpenOffset;
        if (sr > 6) {
            float3 luma = float3(print.lumaR, print.lumaG, print.lumaB);
            float center = dot(pixel.rgb, luma);
            float sensor = r1 > 0 ? cloud_blurred_luma(dye, id, r1, luma, sharpWeights) : center;
            float scaling = r2 > 0 ? cloud_blurred_luma(dye, id, r2, luma, sharpWeights + 2 * r1 + 1) : center;
            float detail = print.sharpenAmount * (center - sensor) + print.scalingAmount * (center - scaling);
            float squared = detail * detail;
            offset += detail * squared / max(squared + print.sharpenThreshold * print.sharpenThreshold, 1e-20f);
        }
        if (p.toned) offset += print_tone_amounts(half4(pixel), tone, info);

        float3 sigma, share;
        for (int c = 0; c < 3; c++) {
            float x = saturate(pixel[c]) * 255.f; int i = min(int(x), 254);
            sigma[c] = mix(grain[i][c], grain[i + 1][c], x - i) * p.amount;
            share[c] = mix(grain[i].w, grain[i + 1].w, x - i);
        }
        float3 f = sqrt(share) * p.ratios.x, g = sqrt(1.f - share) * p.ratios.y;
        float3 rms = sqrt(f * f + g * g);

        float3 za(0.f), zb(0.f);
        int baseRow = id.y - s.firstRow + p.radius;
        for (int i = -p.radius; i <= p.radius; i++) {
            float2 w = tap[abs(i)];
            uint2 at = uint2(id.x, baseRow + i);
            za += w.x * float3(stripSmall.read(at).xyz);
            zb += w.y * float3(stripLarge.read(at).xyz);
        }
        float3 z = (f * za + g * zb) / max(rms, 1e-12f), amount;
        for (int c = 0; c < 3; c++) amount[c] = cloud_positive_fast(pixel[c], sigma[c] * rms[c], z[c], qlut);
        float3 d = saturate(amount + offset);
        float3 rgb = paper_light(unit_lut_domain(d, print.domainMin.xyz, print.domainMax.xyz), lut, print);
        half3 stored = print_storage(tone_curves(manual_print(presence_print(rgb, presence), manual), curves, cp), cp);
        out.write(float4(float3(stored), p.toned ? 1.f : pixel.a), uint2(id));
    }

    kernel void cloud_strip_print_output_tile(texture2d<float,access::read> dye [[texture(0)]],
                                        texture2d<float,access::write> out [[texture(1)]],
                                        texture3d<half,access::read> lut [[texture(2)]],
                                        texture2d<float,access::read> curves [[texture(3)]],
                                        texture2d<float,access::read> qlut [[texture(4)]],
                                        constant CloudBrick &p [[buffer(0)]], device const float2 *tap [[buffer(1)]],
                                        device const float4 *grain [[buffer(2)]], constant PrintParams &print [[buffer(3)]],
                                        constant ManualCurveParameters &manual [[buffer(4)]], constant ToneCurveParameters &cp [[buffer(5)]],
                                        constant PresencePrintParameters &presence [[buffer(6)]], constant float4 *tone [[buffer(7)]],
                                        constant PrintToneTableInfo &info [[buffer(8)]], constant float *sharpWeights [[buffer(9)]],
                                        texture2d<float,access::read> stripA [[texture(5)]],
                                        texture2d<float,access::read> stripB [[texture(6)]], constant CloudStrip &s [[buffer(10)]],
                                        uint2 tgid [[threadgroup_position_in_grid]], uint2 tid [[thread_position_in_threadgroup]]) {
        threadgroup float tgLuma[20 * 20];
        threadgroup float tgHBlur[8 * 20];
        threadgroup packed_float3 tgLight[64 * 25];

        uint linear = tid.y * 16u + tid.x;
        uint2 own = uint2(linear & 7u, (linear >> 3) & 7u);
        int part = int(linear >> 6);
        int2 tileOrigin = int2(tgid) * 8 + int2(0, s.firstRow);
        int2 outSz = p.outputSize, fullSz = p.full;

        float3 sharpenOffset(0.f);
        int r1 = int(print.sharpenRadius), r2 = int(print.scalingRadius);
        int sr = max(r1, r2);
        if (sr > 0 && sr <= 6) {
            float3 luma = float3(print.lumaR, print.lumaG, print.lumaB);
            int lumaW = 8 + 2 * sr;
            int totalLuma = lumaW * lumaW;
            int2 last = int2(dye.get_width() - 1, dye.get_height() - 1);
            for (int idx = int(linear); idx < totalLuma; idx += 256) {
                int ly = idx / lumaW;
                int lx = idx - ly * lumaW;
                uint2 loc = uint2(clamp(tileOrigin + int2(lx - sr, ly - sr), int2(0), last));
                tgLuma[idx] = dot(luma, dye.read(loc).rgb);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            float center = tgLuma[(int(own.y) + sr) * lumaW + (int(own.x) + sr)];
            float sensor = center;
            if (r1 > 0) {
                int hRows = 8 + 2 * r1;
                for (int idx = int(linear); idx < hRows * 8; idx += 256) {
                    int hy = idx >> 3;
                    int hx = idx & 7;
                    int srcY = hy + (sr - r1);
                    float s = 0.f;
                    for (int x = -r1; x <= r1; x++) { s += sharpWeights[x + r1] * tgLuma[srcY * lumaW + (hx + sr + x)]; }
                    tgHBlur[idx] = s;
                }
                threadgroup_barrier(mem_flags::mem_threadgroup);
                sensor = 0.f;
                for (int y = -r1; y <= r1; y++) { sensor += sharpWeights[y + r1] * tgHBlur[(int(own.y) + r1 + y) * 8 + int(own.x)]; }
            }
            float scaling = center;
            if (r2 > 0) {
                threadgroup_barrier(mem_flags::mem_threadgroup);
                constant float *sw2 = sharpWeights + 2 * r1 + 1;
                int hRows = 8 + 2 * r2;
                for (int idx = int(linear); idx < hRows * 8; idx += 256) {
                    int hy = idx >> 3;
                    int hx = idx & 7;
                    int srcY = hy + (sr - r2);
                    float s = 0.f;
                    for (int x = -r2; x <= r2; x++) { s += sw2[x + r2] * tgLuma[srcY * lumaW + (hx + sr + x)]; }
                    tgHBlur[idx] = s;
                }
                threadgroup_barrier(mem_flags::mem_threadgroup);
                scaling = 0.f;
                for (int y = -r2; y <= r2; y++) { scaling += sw2[y + r2] * tgHBlur[(int(own.y) + r2 + y) * 8 + int(own.x)]; }
            }
            float detail = print.sharpenAmount * (center - sensor) + print.scalingAmount * (center - scaling);
            float squared = detail * detail;
            sharpenOffset = float3(detail * squared / max(squared + print.sharpenThreshold * print.sharpenThreshold, 1e-20f));
        }

        int2 id = tileOrigin + int2(own);
        bool inside = id.x < p.outputSize.x && id.y < p.outputSize.y && id.y < s.endRow;
        float4 pixel = dye.read(uint2(min(id, p.outputSize - 1)));
        float3 offset = float3(print.offsetR, print.offsetG, print.offsetB) + sharpenOffset;
        if (sr > 6) {
            float3 luma = float3(print.lumaR, print.lumaG, print.lumaB);
            float center = dot(pixel.rgb, luma);
            float sensor = r1 > 0 ? cloud_blurred_luma(dye, id, r1, luma, sharpWeights) : center;
            float scaling = r2 > 0 ? cloud_blurred_luma(dye, id, r2, luma, sharpWeights + 2 * r1 + 1) : center;
            float detail = print.sharpenAmount * (center - sensor) + print.scalingAmount * (center - scaling);
            float squared = detail * detail;
            offset += detail * squared / max(squared + print.sharpenThreshold * print.sharpenThreshold, 1e-20f);
        }
        if (p.toned) offset += print_tone_amounts(half4(pixel), tone, info);

        float3 sigma, share;
        for (int c = 0; c < 3; c++) {
            float x = saturate(pixel[c]) * 255.f; int i = min(int(x), 254);
            sigma[c] = mix(grain[i][c], grain[i + 1][c], x - i) * p.amount;
            share[c] = mix(grain[i].w, grain[i + 1].w, x - i);
        }
        float3 f = sqrt(share) * p.ratios.x, g = sqrt(1.f - share) * p.ratios.y;
        float3 rms = sqrt(f * f + g * g);
        float3 invRms = 1.f / max(rms, 1e-12f);
        float3 sigmaRms = sigma * rms;

        int2 l = id * fullSz, r = l + fullSz;
        int2 lo = l / outSz, hi = (r + outSz - 1) / outSz;
        float3 rgb(0.f);
        float2 invFull = 1.f / float2(p.full);
        // The pixel's rows of cells, a quarter each by its four threads, each light as `cloud_print_output_tile_narrow` makes
        // it, then summed in its order.
        if (inside) {
            for (int y = lo.y + part; y < hi.y; y += 4) {
                for (int x = lo.x; x < hi.x; x++) {
                    uint2 at = uint2(x, y - s.fineTop);
                    float3 za = stripA.read(at).xyz, zb = stripB.read(at).xyz;
                    float3 z = (f * za + g * zb) * invRms, amount;
                    for (int c = 0; c < 3; c++) amount[c] = cloud_positive_fast(pixel[c], sigmaRms[c], z[c], qlut);
                    float3 d = saturate(amount + offset);
                    float3 light = paper_light(unit_lut_domain(d, print.domainMin.xyz, print.domainMax.xyz), lut, print);
                    tgLight[(linear & 63u) * 25u + uint((y - lo.y) * 5 + (x - lo.x))] = light;
                }
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (!inside || part != 0) return;
        for (int y = lo.y; y < hi.y; y++) {
            for (int x = lo.x; x < hi.x; x++) {
                float3 light = tgLight[linear * 25u + uint((y - lo.y) * 5 + (x - lo.x))];
                int2 cell = int2(x, y);
                int2 overlap = min((cell + 1) * outSz, r) - max(cell * outSz, l);
                float2 weight = float2(overlap) * invFull;
                rgb += light * (weight.x * weight.y);
            }
        }
        half3 stored = print_storage(tone_curves(manual_print(presence_print(rgb, presence), manual), curves, cp), cp);
        out.write(float4(float3(stored), p.toned ? 1.f : pixel.a), uint2(id));
    }

    kernel void cloud_strip_print_fine_reduce(texture2d<float,access::read> dye [[texture(0)]],
                                        texture2d<float,access::write> out [[texture(1)]],
                                        texture3d<half,access::read> lut [[texture(2)]],
                                        texture2d<float,access::read> curves [[texture(3)]],
                                        texture2d<float,access::read> qlut [[texture(4)]],
                                        constant CloudBrick &p [[buffer(0)]], device const float2 *tap [[buffer(1)]],
                                        device const float4 *grain [[buffer(2)]], constant PrintParams &print [[buffer(3)]],
                                        constant ManualCurveParameters &manual [[buffer(4)]], constant ToneCurveParameters &cp [[buffer(5)]],
                                        constant PresencePrintParameters &presence [[buffer(6)]], constant float4 *tone [[buffer(7)]],
                                        constant PrintToneTableInfo &info [[buffer(8)]], constant float *sharpWeights [[buffer(9)]],
                                        texture2d<half,access::read> stripSmall [[texture(5)]],
                                        texture2d<half,access::read> stripLarge [[texture(6)]], constant CloudStrip &strip [[buffer(10)]],
                                        uint2 tgid [[threadgroup_position_in_grid]], uint2 tid [[thread_position_in_threadgroup]],
                                        uint simdId [[simdgroup_index_in_threadgroup]], uint laneId [[thread_index_in_simdgroup]],
                                        uint simdCount [[simdgroups_per_threadgroup]]) {
        threadgroup float4 tgPixel[4];
        threadgroup float3 tgOffset[4];
        threadgroup float3 tgSigmaRms[4];
        threadgroup float3 tgF[4];
        threadgroup float3 tgG[4];
        threadgroup float3 tgInvRms[4];
        threadgroup int2 tgL[4];
        threadgroup int2 tgR[4];
        threadgroup int2 tgLo[4];
        threadgroup int2 tgHi[4];
        threadgroup float3 tgReduce[32 * 4];

        uint linear = tid.y * 16u + tid.x;
        int tileSide = p.tileWidth;
        int2 tileOrigin = int2(tgid) * tileSide + int2(0, strip.firstRow);
        int2 tileEnd = min(tileOrigin + tileSide, p.outputSize);
        int countX = tileEnd.x - tileOrigin.x;
        int countY = tileEnd.y - tileOrigin.y;
        int nPix = countX * countY;
        int2 outSz = p.outputSize, fullSz = p.full;

        if (int(linear) < nPix) {
            int k = int(linear);
            int2 id = tileOrigin + int2(k % countX, k / countX);
            float4 pixel = dye.read(uint2(id));
            float3 offset = float3(print.offsetR, print.offsetG, print.offsetB);
            if (print.sharpenRadius || print.scalingRadius) {
                float3 luma = float3(print.lumaR, print.lumaG, print.lumaB);
                float center = dot(pixel.rgb, luma);
                int r = int(print.sharpenRadius);
                float sensor = r > 0 ? cloud_blurred_luma(dye, id, r, luma, sharpWeights) : center;
                float scaling = print.scalingRadius > 0 ? cloud_blurred_luma(dye, id, int(print.scalingRadius), luma, sharpWeights + 2 * r + 1) : center;
                float detail = print.sharpenAmount * (center - sensor) + print.scalingAmount * (center - scaling);
                float squared = detail * detail;
                offset += detail * squared / max(squared + print.sharpenThreshold * print.sharpenThreshold, 1e-20f);
            }
            if (p.toned) offset += print_tone_amounts(half4(pixel), tone, info);
            float3 sigma, share;
            for (int c = 0; c < 3; c++) {
                float x = saturate(pixel[c]) * 255.f; int i = min(int(x), 254);
                sigma[c] = mix(grain[i][c], grain[i + 1][c], x - i) * p.amount;
                share[c] = mix(grain[i].w, grain[i + 1].w, x - i);
            }
            float3 f = sqrt(share) * p.ratios.x, g = sqrt(1.f - share) * p.ratios.y;
            float3 rms = sqrt(f * f + g * g);
            int2 l = id * fullSz, r = l + fullSz;
            tgPixel[k] = pixel;
            tgOffset[k] = offset;
            tgSigmaRms[k] = sigma * rms;
            tgF[k] = f;
            tgG[k] = g;
            tgInvRms[k] = 1.f / max(rms, 1e-12f);
            tgL[k] = l;
            tgR[k] = r;
            tgLo[k] = l / outSz;
            tgHi[k] = (r + outSz - 1) / outSz;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        // The first and last pixels already computed the tile's outer boundaries.
        int2 fineMin = tgLo[0];
        int2 fineMax = tgHi[nPix - 1];
        float3 acc[4] = { float3(0.f), float3(0.f), float3(0.f), float3(0.f) };
        float2 invFull = 1.f / float2(p.full);

        for (int fy0 = fineMin.y; fy0 < fineMax.y; fy0 += 16) {
            int chunkH = min(16, fineMax.y - fy0);
            for (int fx0 = fineMin.x; fx0 < fineMax.x; fx0 += 16) {
                int chunkW = min(16, fineMax.x - fx0);
                if (int(tid.x) < chunkW && int(tid.y) < chunkH) {
                    int2 cell = int2(fx0 + int(tid.x), fy0 + int(tid.y));
                    float3 za(0.f), zb(0.f);
                    int baseRow = cell.y - strip.fineTop + p.radius;
                    for (int i = -p.radius; i <= p.radius; i++) {
                        float2 w = tap[abs(i)];
                        uint2 at = uint2(cell.x, baseRow + i);
                        za += w.x * float3(stripSmall.read(at).xyz);
                        zb += w.y * float3(stripLarge.read(at).xyz);
                    }
                    int2 cellLeft = cell * outSz, cellRight = cellLeft + outSz;
                    // A tile has one or two rows and columns. A fine cell can straddle both
                    // inner boundaries. Pack its covered pixels in row-major order so lanes
                    // process their first overlap together, even for different output pixels.
                    uint mask = 1u;
                    if (nPix > 1) {
                        int2 hi = tgHi[0], lo = tgLo[nPix - 1];
                        uint columns = cell.x < hi.x ? 1u : 0u;
                        if (countX == 2 && cell.x >= lo.x) columns |= 2u;
                        mask = cell.y < hi.y ? columns : 0u;
                        if (countY == 2 && cell.y >= lo.y) mask |= columns << uint(countX);
                    }
                    while (mask) {
                        int k = int(ctz(mask));
                        mask &= mask - 1u;
                        float3 z = (tgF[k] * za + tgG[k] * zb) * tgInvRms[k], amount;
                        float4 px = tgPixel[k];
                        float3 sr = tgSigmaRms[k];
                        for (int c = 0; c < 3; c++) amount[c] = cloud_positive_fast(px[c], sr[c], z[c], qlut);
                        float3 d = saturate(amount + tgOffset[k]);
                        float3 light = paper_light(unit_lut_domain(d, print.domainMin.xyz, print.domainMax.xyz), lut, print);
                        int2 overlap = min(cellRight, tgR[k]) - max(cellLeft, tgL[k]);
                        float2 weight = float2(overlap) * invFull;
                        acc[k] += light * (weight.x * weight.y);
                    }
                }
            }
        }

        for (int k = 0; k < nPix; k++) {
            float3 s = simd_sum(acc[k]);
            if (laneId == 0u) tgReduce[simdId * 4u + uint(k)] = s;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        if (int(linear) < nPix) {
            int k = int(linear);
            float3 rgb(0.f);
            for (uint g = 0u; g < simdCount; g++) rgb += tgReduce[g * 4u + uint(k)];
            half3 stored = print_storage(tone_curves(manual_print(presence_print(rgb, presence), manual), curves, cp), cp);
            int2 id = tileOrigin + int2(k % countX, k / countX);
            out.write(float4(float3(stored), p.toned ? 1.f : tgPixel[k].a), uint2(id));
        }
    }

    """

    /// The strip grain's library: `shaderLibrary()`'s whole text, kernels and all, then the strip kernels. Not the text without its
    /// kernels the masked and 32-bit dye libraries are made from: the compiler inlines and fuses today's functions by what calls them,
    /// and only beside today's kernels does it make the strip kernels' sums theirs, to the bit. After the text without its kernels the
    /// output tile's prints differed from `cloud_print_output_tile`'s by one unit in the last place, in one half float in 50,000 to
    /// 160,000 (`GrainStripExactnessTests`).
    static func cloudStripLibrary() -> String {
        [toneBase, lut3D, printTone, cloudStripKernels].joined(separator: "\n")
    }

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

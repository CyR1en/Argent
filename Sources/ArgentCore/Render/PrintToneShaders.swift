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
    static inline float gamma_cdf(float k,float x,float lg) {
        float pref=exp(k*log(x)-x-lg);
        if(x<k+1.f) {
            float t=1.f,sum=t;
            for(int i=1;i<=96;i++) { t*=x/(k+i); sum+=t; if(t<sum*2e-7f) break; }
            return pref*sum;
        }
        float b=x+1.f-k, c=1e25f, d=1.f/b, h=d;
        for(int i=1;i<=64;i++) {
            float an=float(i)*(k-i); b+=2.f;
            d=1.f/(an*d+b); c=b+an/c;
            float f=d*c; h*=f; if(abs(f-1.f)<3e-7f) break;
        }
        return 1.f-k*pref*h;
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
        for(int i=0;i<24;i++) {
            float m=.5f*(lo+hi);
            if(gamma_cdf(k,exp(m),lg)<u) lo=m; else hi=m;
        }
        float exact=a*(exp(.5f*(lo+hi))/k);
        return mix(exact,wh,smoothstep(24.f,32.f,k));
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

extension ShaderSource {
    static let defringe = #"""
    #include <metal_stdlib>
    using namespace metal;
    struct DefringeParams {
        uint firstRow, scratchFirstRow;
        float purpleRadius, purpleLow, purpleHigh, greenRadius, greenLow, greenHigh;
        float chromaLow, chromaHigh, y0, donorColour, frontier, feather;
        uint endRow, layerRows, colours;
    };
    // Rows per flagged block, and columns per horizontal threadgroup as main's kernel takes them.
    #define DF_ROWS 8
    #define DF_SPAN 128
    float3 yk(float3 rgb) { return float3(dot(rgb, float3(0.2627,0.6780,0.0593)), rgb.r-rgb.g, rgb.b-rgb.g); }
    float camera_angle(float2 e) {
        float angle = atan2(0.629564*e.x-0.533624*e.y, 0.343440*e.x+0.183699*e.y) * (180.0/M_PI_F);
        return angle < 0 ? angle + 360 : angle;
    }
    float hue_score(float2 e, float low, float high, constant float* table, float feather) {
        float angle = camera_angle(e);
        float x = angle/5;
        int j = min(int(x),71);
        float K = mix(table[21+j], table[21+(j+1)%72], x-j);
        float a = angle;
        if (a < (table[0]+table[20])*0.5-180) a += 360;
        int i = 0;
        for (int n=1; n<20; ++n) if (a >= table[n]) i=n;
        float t = i*5 + 5*(a-table[i])/(table[i+1]-table[i]);
        return K * clamp((t-low+feather)/feather,0.0,1.0) * clamp((high+feather-t)/feather,0.0,1.0);
    }
    float weight(float3 p, float low, float high, constant float* table, constant DefringeParams& P) {
        float floor=smoothstep(P.chromaLow,P.chromaHigh,length(p.yz)/(p.x+P.y0));
        return floor==0 ? 0 : floor*hue_score(p.yz,low,high,table,P.feather);
    }

    // Measure a narrow peak in chroma across a luminance step. Check both sides:
    // a coloured surface normally continues on one, and a thin coloured line on
    // a flat background has no step. A neighbour along the edge rejects specks.
    kernel void defringe_measure(texture2d<half, access::read> scene [[texture(0)]],
                                 device atomic_uint* counts [[buffer(0)]],
                                 constant float4& angles [[buffer(1)]],
                                 uint2 gid [[thread_position_in_grid]]) {
        constexpr int reach = 8;
        if (any(gid < uint2(reach)) || gid.x + reach >= scene.get_width() || gid.y + reach >= scene.get_height()) return;
        float3 p = yk(float3(scene.read(gid).rgb));
        float magnitude = length(p.yz);
        if (!(p.x > 0.012f && magnitude > 0.14f * (p.x + 0.004f))) return;
        float angle = camera_angle(p.yz);
        if (angle < 90) angle += 360;
        if (!((angle >= angles.x && angle < angles.y) || (angle >= angles.z && angle < angles.w))) return;
        // Bin zero counts every qualifying pixel so repeating textures cannot fall between samples.
        // Bins 1...8 count candidates by width.
        uint bin = (uint(angle) % 360) * (reach + 1);
        atomic_fetch_add_explicit(&counts[bin], 1u, memory_order_relaxed);

        // A sloping rim may cross both axes. Give it one vote at the shorter span.
        int2 at = int2(gid);
        int shortest = reach + 1;
        for (int axis = 0; axis < 2 && shortest > 1; ++axis) {
            int2 step = axis == 0 ? int2(1,0) : int2(0,1);
            float3 a = yk(float3(scene.read(uint2(at - reach*step)).rgb));
            float3 b = yk(float3(scene.read(uint2(at + reach*step)).rgb));
            float bright = max(a.x,b.x), dark = min(a.x,b.x);
            if (bright < 0.10f || bright < 3 * dark || p.x < dark*0.8f || p.x > bright*1.2f) continue;
            if (max(length(a.yz),length(b.yz)) > 0.65f * magnitude) continue;
            // A one-pixel diagonal continues one column to either side in the next row.
            bool continues = false;
            for (int offset = -1; offset <= 1; ++offset) {
                float2 next = yk(float3(scene.read(uint2(at + step.yx + offset*step)).rgb)).yz;
                if (length(next) >= 0.4f*magnitude && dot(next,p.yz) >= 0.9f*magnitude*length(next)) {
                    continues = true;
                    break;
                }
            }
            if (!continues) continue;
            // Count the contiguous stripe along the normal, stopping at a
            // neutral or opposite-coloured neighbour even on a two-tone rim.
            int width = 1;
            for (int side = -1; side <= 1; side += 2) {
                for (int d = 1; d < reach && width < shortest; ++d) {
                    float3 q = yk(float3(scene.read(uint2(at + side*step*d)).rgb));
                    if (dot(q.yz,p.yz) < 0.5f*magnitude*magnitude) break;
                    ++width;
                }
            }
            shortest = min(shortest, width);
        }
        if (shortest <= reach) {
            atomic_fetch_add_explicit(&counts[bin+shortest], 1u, memory_order_relaxed);
        }
    }

    // The kernels below are main's (c4850806), run only where they may change a pixel: everything they compute is computed as
    // there, and what they leave out a pixel's repair would not have read, so the output is main's bit for bit.

    // Whether a track's hue window takes `angle`: its coordinate as `hue_score` finds it, within the band's window widened by the
    // feather and a margin far past any rounding of the arithmetic (hues 0 to 100 keep the window far from the coordinate's jump
    // where the turn wraps). A NaN does.
    bool may_weigh(float angle, float low, float high, constant float* table, float feather) {
        float a = angle;
        if (a < (table[0]+table[20])*0.5-180) a += 360;
        int i = 0;
        for (int n=1; n<20; ++n) if (a >= table[n]) i=n;
        float t = i*5 + 5*(a-table[i])/(table[i+1]-table[i]);
        return !(t <= low-feather-0.05f) && !(t >= high+feather+0.05f);
    }
    // Most pixels of a frame have no weight, and the repair leaves them as they are. A thread per pixel of the band, a threadgroup
    // per 32 columns of an 8-row block: the scene copied to the output, which the repair overwrites where it takes a pixel; per
    // column and block which bands may weigh a pixel the repair takes (p.x above zero), with the chroma above the floor's low edge
    // by a margin and the hue in the window (a pixel neither marks is one `weight` gives nothing in either); per block and span of
    // 128 columns the same for the horizontal pass; and the marked blocks listed for the repair's indirect dispatch, 8 to a group.
    kernel void defringe_flags(texture2d<half,access::read> scene [[texture(0)]], texture2d<half,access::write> out [[texture(2)]],
                               texture2d<uint,access::write> flags [[texture(3)]],
                               constant DefringeParams& P [[buffer(0)]], constant float* tables [[buffer(1)]],
                               device atomic_uint* control [[buffer(2)]], device uint* list [[buffer(3)]],
                               device atomic_uint* spans [[buffer(4)]],
                               uint2 gid [[thread_position_in_grid]], uint2 group [[threadgroup_position_in_grid]],
                               uint2 local [[thread_position_in_threadgroup]]) {
        threadgroup uint bitsOf[32 * DF_ROWS];
        const uint width = scene.get_width(), y = P.firstRow + gid.y;
        uint bits = 0;
        if (gid.x < width && y < P.endRow) {
            const half4 original = scene.read(uint2(gid.x, y));
            out.write(original, uint2(gid.x, y));
            const float3 p = yk(float3(original.rgb));
            if (!(p.x <= 0) && !(length(p.yz)/(p.x+P.y0) <= P.chromaLow*0.999f)) {
                float angle = camera_angle(p.yz);
                const bool purple = P.purpleRadius > 0;
                if ((purple || P.greenRadius > 0) && may_weigh(angle, purple ? P.purpleLow : P.greenLow, purple ? P.purpleHigh : P.greenHigh,
                                                               tables + (purple ? 0 : 93), P.feather)) {
                    bits |= 1u;
                }
                if (P.colours == 2 && may_weigh(angle, P.greenLow, P.greenHigh, tables + 93, P.feather)) { bits |= 2u; }
            }
        }
        bitsOf[local.y * 32 + local.x] = bits;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (local.y != 0) { return; }
        uint all = 0;
        for (int k = 0; k < DF_ROWS; ++k) { all |= bitsOf[k * 32 + local.x]; }
        if (gid.x < width) { flags.write(uint4(all), uint2(gid.x, group.y)); }
        const uint listed = gid.x < width && all != 0 ? 1u : 0u;
        const uint before = simd_prefix_exclusive_sum(listed), total = simd_sum(listed);
        if (total == 0) { return; }
        const uint across = simd_or(all);
        uint base = 0;
        if (local.x == 0) {
            atomic_fetch_or_explicit(&spans[group.y * ((width + DF_SPAN - 1) / DF_SPAN) + gid.x / DF_SPAN], across, memory_order_relaxed);
            base = atomic_fetch_add_explicit(&control[0], total, memory_order_relaxed);
            const uint groups = (base + total + 7) / 8 - (base + 7) / 8;
            if (groups != 0) { atomic_fetch_add_explicit(&control[1], groups, memory_order_relaxed); }
        }
        base = simd_broadcast_first(base);
        if (listed != 0) { list[base + before] = gid.x | (group.y << 16); }
    }
    // Share each donor's hue calculation across the horizontal stencil. Only where the repair reads a sum: a threadgroup whose
    // span has no block of its band marked within the band's reach of its row returns at once, a column with none takes no sum,
    // and a donor no column that does takes is not made. Each band's sums are a layer of rows of one texture.
    kernel void defringe_horizontal(texture2d<float,access::read> scene [[texture(0)]],
                                    texture2d<float,access::write> sums [[texture(1)]],
                                    texture2d<uint,access::read> flags [[texture(3)]],
                                    constant DefringeParams& P [[buffer(0)]], constant float* tables [[buffer(1)]],
                                    device const uint* spans [[buffer(4)]],
                                    uint3 gid [[thread_position_in_grid]], uint tid [[thread_index_in_threadgroup]]) {
        // The donors each column that takes a sum reads, tid to tid + 2 * halo, as bits (main's 168 donors and more).
        threadgroup atomic_uint wanted[6];
        bool need = false;
        {
            const int reach = int(ceil(gid.z==0 && P.purpleRadius>0 ? P.purpleRadius : P.greenRadius));
            const int first = int(P.firstRow), row = int(gid.y + P.scratchFirstRow);
            const int lo = max(first, row - reach), hi = min(int(P.endRow) - 1, row + reach);
            const uint span = gid.x / DF_SPAN, perRow = (scene.get_width() + DF_SPAN - 1) / DF_SPAN;
            bool spanned = false;
            for (int b = (lo - first) / DF_ROWS; lo <= hi && b <= (hi - first) / DF_ROWS && !spanned; ++b) {
                spanned = (spans[uint(b) * perRow + span] & (1u << gid.z)) != 0;
            }
            if (!spanned) { return; }
            if (gid.x < scene.get_width() && lo <= hi) {
                for (int b = (lo - first) / DF_ROWS; b <= (hi - first) / DF_ROWS && !need; ++b) {
                    need = (flags.read(uint2(gid.x, uint(b))).r & (1u << gid.z)) != 0;
                }
            }
            if (tid < 6) { atomic_store_explicit(&wanted[tid], 0u, memory_order_relaxed); }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (need) {
                for (int i = int(tid), end = min(int(tid) + 2 * reach, 6 * 32 - 1); i <= end;) {
                    const int last = min(end, (i | 31));
                    const uint count = uint(last - i + 1);
                    atomic_fetch_or_explicit(&wanted[i >> 5], (count == 32 ? ~0u : (1u << count) - 1u) << (i & 31), memory_order_relaxed);
                    i = last + 1;
                }
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            uint any = 0;
            for (int w = 0; w < 6; ++w) { any |= atomic_load_explicit(&wanted[w], memory_order_relaxed); }
            if (any == 0) { return; }
        }
        bool purple=gid.z==0 && P.purpleRadius>0;
        float r=purple ? P.purpleRadius : P.greenRadius;
        float low=purple ? P.purpleLow : P.greenLow, high=purple ? P.purpleHigh : P.greenHigh;
        constant float* table=tables+(purple ? 0 : 93);
        int halo=int(ceil(r)), start=int(gid.x)-int(tid)-halo;
        uint y=gid.y+P.scratchFirstRow;
        threadgroup float3 donors[168];
        for (int i=int(tid); i<128+2*halo; i+=128) {
            int x=start+i;
            float3 donor=float3(0);
            if (x>=0 && x<int(scene.get_width()) && ((atomic_load_explicit(&wanted[i >> 5], memory_order_relaxed) >> (i & 31)) & 1u) != 0) {
                float3 p=yk(scene.read(uint2(x,y)).rgb);
                float d=1-weight(p,low,high,table,P);
                donor=float3(d,p.x>0 ? d*p.yz/p.x : float2(0));
            }
            donors[i]=donor;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (gid.x>=scene.get_width() || !need) return;
        float3 sum=float3(0);
        for (int dx=-halo; dx<=halo; ++dx)
            sum+=max(0.0,r+1-abs(float(dx)))*donors[int(tid)+halo+dx];
        sums.write(float4(sum,0),uint2(gid.x,gid.y+gid.z*P.layerRows));
    }
    // A pixel of a listed block, a thread each. A pixel of no listed block is one the repair leaves as it is, as the copy has it.
    kernel void defringe_repair(texture2d<half,access::read> scene [[texture(0)]],
                                texture2d<float,access::read> sums [[texture(1)]],
                                texture2d<half,access::write> out [[texture(2)]],
                                constant DefringeParams& P [[buffer(0)]], constant float* tables [[buffer(1)]],
                                device const uint* control [[buffer(2)]], device const uint* list [[buffer(3)]],
                                uint index [[thread_position_in_grid]]) {
        if (index / DF_ROWS >= control[0]) return;
        const uint entry=list[index / DF_ROWS];
        uint2 pos=uint2(entry & 0xffffu, P.firstRow + (entry >> 16) * DF_ROWS + index % DF_ROWS);
        if (pos.y>=P.endRow) return;
        if (pos.x>=scene.get_width() || pos.y>=scene.get_height()) return;
        half4 original=scene.read(pos);
        float3 p=yk(float3(original.rgb));
        if (p.x<=0) { out.write(original,pos); return; }
        float hp=P.purpleRadius>0 ? weight(p,P.purpleLow,P.purpleHigh,tables,P) : 0;
        float hg=P.greenRadius>0 ? weight(p,P.greenLow,P.greenHigh,tables+93,P) : 0;
        float total=max(1.0,hp+hg);
        float2 change=float2(0);
        bool repaired=false;
        for (uint band=0; band<P.colours; ++band) {
            bool purple=band==0 && P.purpleRadius>0;
            float r=purple ? P.purpleRadius : P.greenRadius;
            float h=purple ? hp : hg;
            if (h==0) continue;
            int halo=int(ceil(r));
            float3 sum=float3(0);
            for (int dy=-halo; dy<=halo; ++dy) {
                int y=int(pos.y)+dy;
                if (y>=0 && y<int(scene.get_height()))
                    sum+=max(0.0,r+1-abs(float(dy)))*sums.read(uint2(pos.x,y-int(P.scratchFirstRow)+int(band*P.layerRows))).xyz;
            }
            if (sum.x==0) continue;
            float m=1-pow(P.frontier,sum.x/((r+1)*(r+1)));
            float2 donor=P.donorColour*(sum.yz/sum.x)*p.x;
            change+=(h/total)*m*(donor-p.yz);
            repaired=true;
        }
        if (!repaired) { out.write(original,pos); return; }
        float2 k=p.yz+change;
        float G=p.x-0.2627*k.x-0.0593*k.y;
        out.write(half4(half3(G+k.x,G,G+k.y),original.a),pos);
    }
    """#
}

import Foundation
import Metal
import Testing
@testable import ArgentCore

/// The release's output-stage kernels before the speed pass (main at c4850806), frozen word for word: its area resize
/// (`ShaderSource.shaders`' `area_resize`), its output gamut mapping (`ShaderSource.outputGamut`) and its Defringe
/// (`ShaderSource.defringe`). The parity tests compare
/// the stages and the pictures made from them with these, so they compare the stages with what they replaced, not with
/// themselves. Do not edit the kernels; a change to the stages' bits is a change to the pictures' contract.
enum MainOutputStages {
    static let resizeSource = """
    #include <metal_stdlib>
    using namespace metal;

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
    """

    static let gamutSource = """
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

    static let defringeSource = """
    #include <metal_stdlib>
    using namespace metal;
    struct DefringeParams {
        uint firstRow, scratchFirstRow;
        float purpleRadius, purpleLow, purpleHigh, greenRadius, greenLow, greenHigh;
        float chromaLow, chromaHigh, y0, donorColour, frontier, feather;
    };
    float3 yk(float3 rgb) { return float3(dot(rgb, float3(0.2627,0.6780,0.0593)), rgb.r-rgb.g, rgb.b-rgb.g); }
    float hue_score(float2 e, float low, float high, constant float* table, float feather) {
        float angle = atan2(0.629564*e.x-0.533624*e.y, 0.343440*e.x+0.183699*e.y) * (180.0/M_PI_F);
        if (angle < 0) angle += 360;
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
    // Share each donor's hue calculation across the horizontal stencil.
    kernel void defringe_horizontal(texture2d<float,access::read> scene [[texture(0)]],
                                    texture2d_array<float,access::write> sums [[texture(1)]],
                                    constant DefringeParams& P [[buffer(0)]], constant float* tables [[buffer(1)]],
                                    uint3 gid [[thread_position_in_grid]], uint tid [[thread_index_in_threadgroup]]) {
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
            if (x>=0 && x<int(scene.get_width())) {
                float3 p=yk(scene.read(uint2(x,y)).rgb);
                float d=1-weight(p,low,high,table,P);
                donor=float3(d,p.x>0 ? d*p.yz/p.x : float2(0));
            }
            donors[i]=donor;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (gid.x>=scene.get_width()) return;
        float3 sum=float3(0);
        for (int dx=-halo; dx<=halo; ++dx)
            sum+=max(0.0,r+1-abs(float(dx)))*donors[int(tid)+halo+dx];
        sums.write(float4(sum,0),gid.xy,gid.z);
    }
    kernel void defringe_repair(texture2d<half,access::read> scene [[texture(0)]],
                                texture2d_array<float,access::read> sums [[texture(1)]],
                                texture2d<half,access::write> out [[texture(2)]],
                                constant DefringeParams& P [[buffer(0)]], constant float* tables [[buffer(1)]],
                                uint2 gid [[thread_position_in_grid]]) {
        uint2 pos=uint2(gid.x,gid.y+P.firstRow);
        if (pos.x>=scene.get_width() || pos.y>=scene.get_height()) return;
        half4 original=scene.read(pos);
        float3 p=yk(float3(original.rgb));
        if (p.x<=0) { out.write(original,pos); return; }
        float hp=P.purpleRadius>0 ? weight(p,P.purpleLow,P.purpleHigh,tables,P) : 0;
        float hg=P.greenRadius>0 ? weight(p,P.greenLow,P.greenHigh,tables+93,P) : 0;
        float total=max(1.0,hp+hg);
        float2 change=float2(0);
        bool repaired=false;
        for (uint band=0; band<sums.get_array_size(); ++band) {
            bool purple=band==0 && P.purpleRadius>0;
            float r=purple ? P.purpleRadius : P.greenRadius;
            float h=purple ? hp : hg;
            if (h==0) continue;
            int halo=int(ceil(r));
            float3 sum=float3(0);
            for (int dy=-halo; dy<=halo; ++dy) {
                int y=int(pos.y)+dy;
                if (y>=0 && y<int(scene.get_height()))
                    sum+=max(0.0,r+1-abs(float(dy)))*sums.read(uint2(pos.x,y-int(P.scratchFirstRow)),band).xyz;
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
    """

    /// Main's kernels, compiled once a device.
    final class Kernels {
        let gpu: GPU
        let resize: MTLComputePipelineState
        let gamutCopy: MTLComputePipelineState
        let defringeHorizontal: MTLComputePipelineState, defringeRepair: MTLComputePipelineState

        init(gpu: GPU) throws {
            self.gpu = gpu
            func pipeline(_ source: String, _ name: String) throws -> MTLComputePipelineState {
                let library = try gpu.device.makeLibrary(source: source, options: nil)
                return try gpu.device.makeComputePipelineState(function: try #require(library.makeFunction(name: name)))
            }
            resize = try pipeline(MainOutputStages.resizeSource, "area_resize")
            gamutCopy = try pipeline(MainOutputStages.gamutSource, "output_gamut_copy")
            defringeHorizontal = try pipeline(MainOutputStages.defringeSource, "defringe_horizontal")
            defringeRepair = try pipeline(MainOutputStages.defringeSource, "defringe_repair")
        }

        private func run(_ pipeline: MTLComputePipelineState, _ textures: [MTLTexture], width: Int, height: Int,
                         bytes: (UnsafeRawPointer, Int)? = nil) throws {
            let commandBuffer = try #require(gpu.queue.makeCommandBuffer())
            let encoder = try #require(commandBuffer.makeComputeCommandEncoder())
            encoder.setComputePipelineState(pipeline)
            for (index, texture) in textures.enumerated() { encoder.setTexture(texture, index: index) }
            if let bytes { encoder.setBytes(bytes.0, length: bytes.1, index: 0) }
            // As main's `dispatchPixels`.
            let threadWidth = pipeline.threadExecutionWidth
            encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: threadWidth,
                                                                   height: max(1, pipeline.maxTotalThreadsPerThreadgroup / threadWidth), depth: 1))
            encoder.endEncoding()
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            if let error = commandBuffer.error { throw error }
        }

        /// Main's `AreaResize.size`, frozen with the kernels: each side at `scale`, rounded to the nearest, at least 1. Not the
        /// stage's own, so a change to its sizing shows as a picture of another size rather than both made at the same wrong one.
        static func size(width: Int, height: Int, scale: Double) -> (width: Int, height: Int) {
            (max(1, Int((Double(width) * scale).rounded())), max(1, Int((Double(height) * scale).rounded())))
        }

        /// Main's `AreaResize.resized`: `texture` at `scale`, main's `AreaResize.size` pixels, in half floats.
        func resized(_ texture: MTLTexture, scale: Double) throws -> MTLTexture {
            let size = Self.size(width: texture.width, height: texture.height, scale: scale)
            let output = try GPU.makeTexture(device: gpu.device, width: size.width, height: size.height, usage: [.shaderRead, .shaderWrite])
            try run(resize, [texture, output], width: size.width, height: size.height)
            return output
        }

        /// Main's `OutputGamutStage.map` into a copy (in place it wrote the same values, changed pixels only): `nil` for the clip.
        func mapped(_ texture: MTLTexture, into space: OutputSpace, gamut: OutputGamut) throws -> MTLTexture? {
            guard var parameters = gamut.parameters(for: space) else { return nil }
            let output = try GPU.makeTexture(device: gpu.device, width: texture.width, height: texture.height,
                                             usage: [.shaderRead, .shaderWrite], pixelFormat: texture.pixelFormat)
            try withUnsafeBytes(of: &parameters) {
                try run(gamutCopy, [texture, output], width: texture.width, height: texture.height, bytes: ($0.baseAddress!, $0.count))
            }
            return output
        }

        /// Main's `Defringe.repair`: its sums in an array texture of a band's rows and their halo, per band of 512 rows the
        /// horizontal pass then the repair, each in an encoder of its own.
        func defringed(_ source: MTLTexture, into destination: MTLTexture, with parameters: DefringeParameters, scale: Float) throws {
            struct Parameters {
                var firstRow: UInt32, scratchFirstRow: UInt32
                var purpleRadius: Float, purpleLow: Float, purpleHigh: Float
                var greenRadius: Float, greenLow: Float, greenHigh: Float
                var chromaLow: Float = 0.06, chromaHigh: Float = 0.10, y0: Float = 0.004, donorColour: Float = 0.8
                var frontier: Float = 0.075, feather: Float = 3.2
            }
            func radius(_ band: DefringeParameters.Band?) -> Float {
                guard let band, Defringe.runs(amount: band.amount, scale: scale) else { return 0 }
                return Defringe.reach(amount: band.amount) * scale
            }
            var p = Parameters(firstRow: 0, scratchFirstRow: 0, purpleRadius: radius(parameters.purple),
                               purpleLow: parameters.purple?.hueLow ?? 0, purpleHigh: parameters.purple?.hueHigh ?? 0,
                               greenRadius: radius(parameters.green), greenLow: parameters.green?.hueLow ?? 0,
                               greenHigh: parameters.green?.hueHigh ?? 0)
            let tracks = Defringe.HueTrack.purple, green = Defringe.HueTrack.green
            let values = tracks.knots + tracks.strength + green.knots + green.strength
            let tables = try #require(values.withUnsafeBytes {
                gpu.device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
            })
            let colours = p.purpleRadius > 0 && p.greenRadius > 0 ? 2 : 1
            let halo = Int(ceil(max(p.purpleRadius, p.greenRadius)))
            let bandRows = 512
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: source.width,
                                                                      height: min(source.height, bandRows + 2 * halo), mipmapped: false)
            descriptor.textureType = .type2DArray
            descriptor.arrayLength = colours
            descriptor.storageMode = .private
            descriptor.usage = [.shaderRead, .shaderWrite]
            let sums = try #require(gpu.device.makeTexture(descriptor: descriptor))
            let commandBuffer = try #require(gpu.queue.makeCommandBuffer())
            for first in stride(from: 0, to: source.height, by: bandRows) {
                let rows = min(bandRows, source.height - first)
                let scratchFirst = max(0, first - halo)
                let scratchRows = min(source.height, first + rows + halo) - scratchFirst
                p.firstRow = UInt32(first)
                p.scratchFirstRow = UInt32(scratchFirst)
                let encoder = try #require(commandBuffer.makeComputeCommandEncoder())
                encoder.setComputePipelineState(defringeHorizontal)
                encoder.setTexture(source, index: 0)
                encoder.setTexture(sums, index: 1)
                encoder.setBuffer(tables, offset: 0, index: 1)
                encoder.setBytes(&p, length: MemoryLayout<Parameters>.stride, index: 0)
                encoder.dispatchThreadgroups(MTLSize(width: (source.width + 127) / 128, height: scratchRows, depth: colours),
                                             threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
                encoder.endEncoding()
                let repair = try #require(commandBuffer.makeComputeCommandEncoder())
                repair.setComputePipelineState(defringeRepair)
                repair.setTexture(source, index: 0)
                repair.setTexture(sums, index: 1)
                repair.setTexture(destination, index: 2)
                repair.setBuffer(tables, offset: 0, index: 1)
                repair.setBytes(&p, length: MemoryLayout<Parameters>.stride, index: 0)
                let threadWidth = defringeRepair.threadExecutionWidth
                repair.dispatchThreads(MTLSize(width: source.width, height: rows, depth: 1),
                                       threadsPerThreadgroup: MTLSize(width: threadWidth,
                                                                      height: max(1, defringeRepair.maxTotalThreadsPerThreadgroup / threadWidth), depth: 1))
                repair.endEncoding()
            }
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            if let error = commandBuffer.error { throw error }
        }
    }
}

import Foundation
import Metal
import simd

/// Bounded D50 Lab offsets in the target's lens-corrected raster, bottom row first.
package struct MaterialPrint: Sendable, Hashable, Codable {
    package static let version = "1"
    package static let limit: Float = 12
    package let width: Int
    package let height: Int
    package let lensDigest: String
    private let samples: Data

    package init?(width: Int, height: Int, lensDigest: String, values: [SIMD3<Float>]) {
        self.width = width
        self.height = height
        self.lensDigest = lensDigest
        guard Self.validSize(width, height), values.count == width * height,
              lensDigest.count == 64, lensDigest.allSatisfy(\.isHexDigit),
              values.allSatisfy({ rgb in rgb.indices.allSatisfy { abs(rgb[$0]) <= Self.limit } }) else { return nil }
        let packed = values.flatMap { rgb in
            [rgb.x, rgb.y, rgb.z, 0].map { Float16($0).bitPattern.littleEndian }
        }
        samples = packed.withUnsafeBytes { Data($0) }
    }

    private static func validSize(_ width: Int, _ height: Int) -> Bool {
        (2...480).contains(width) && (2...480).contains(height)
    }

    private enum CodingKeys: String, CodingKey { case width, height, lensDigest, samples }

    package init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        width = try values.decode(Int.self, forKey: .width)
        height = try values.decode(Int.self, forKey: .height)
        lensDigest = try values.decode(String.self, forKey: .lensDigest)
        samples = try values.decode(Data.self, forKey: .samples)
        guard Self.validSize(width, height), samples.count == width * height * 8,
              lensDigest.count == 64, lensDigest.allSatisfy(\.isHexDigit),
              samples.withUnsafeBytes({ bytes in
                  stride(from: 0, to: bytes.count, by: 2).allSatisfy {
                      let bits = bytes.loadUnaligned(fromByteOffset: $0, as: UInt16.self)
                      return abs(Float16(bitPattern: UInt16(littleEndian: bits))) <= Float16(Self.limit)
                  }
              })
        else {
            throw DecodingError.dataCorruptedError(forKey: .samples, in: values, debugDescription: "Invalid material print field.")
        }
    }

    func upload(to texture: MTLTexture) {
        samples.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                            withBytes: base, bytesPerRow: width * 8)
        }
    }
}

struct MaterialPrintPass {
    private let gpu: GPU
    private let pipeline: MTLComputePipelineState

    init(gpu: GPU) throws {
        self.gpu = gpu
        let library = try gpu.device.makeLibrary(source: Self.source, options: nil)
        guard let function = library.makeFunction(name: "material_print") else {
            throw GPUError.shaderFunctionMissing("material_print")
        }
        pipeline = try gpu.device.makeComputePipelineState(function: function)
    }

    func apply(_ field: MaterialPrint, to print: MTLTexture) throws -> Double {
        let texture = try gpu.makeTexture(width: field.width, height: field.height, usage: .shaderRead)
        field.upload(to: texture)
        guard let commands = gpu.queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        guard let encoder = commands.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(print, index: 0)
        encoder.setTexture(texture, index: 1)
        encoder.dispatchPixels(pipeline, width: print.width, height: print.height)
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        if let error = commands.error { throw error }
        return commands.gpuEndTime - commands.gpuStartTime
    }

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;

    static float3 to_srgb(float3 rec) {
        return float3(dot(rec, float3( 1.660491f, -0.587641f, -0.072850f)),
                      dot(rec, float3(-0.124550f,  1.132900f, -0.008349f)),
                      dot(rec, float3(-0.018151f, -0.100579f,  1.118730f)));
    }

    static float3 to_rec2020(float3 rgb) {
        return float3(dot(rgb, float3(0.627404f, 0.329283f, 0.043313f)),
                      dot(rgb, float3(0.069097f, 0.919541f, 0.011362f)),
                      dot(rgb, float3(0.016392f, 0.088013f, 0.895595f)));
    }

    static float3 lab(float3 rgb) {
        float3 xyz = float3(dot(rgb, float3(.4360747f, .3850649f, .1430804f)) / .96422f,
                            dot(rgb, float3(.2225045f, .7168786f, .0606169f)),
                            dot(rgb, float3(.0139322f, .0971045f, .7141733f)) / .82521f);
        float3 f = select(xyz * 7.787037f + 4.0f / 29.0f, pow(max(xyz, 0.0f), float3(1.0f / 3.0f)),
                          xyz > .008856452f);
        return float3(116.0f * f.y - 16.0f, 500.0f * (f.x - f.y), 200.0f * (f.y - f.z));
    }

    static float3 linear_srgb(float3 lab) {
        float y = (lab.x + 16.0f) / 116.0f;
        float3 f = float3(y + lab.y / 500.0f, y, y - lab.z / 200.0f);
        float3 xyz = select((f - 4.0f / 29.0f) / 7.787037f, f * f * f, f > 6.0f / 29.0f)
                   * float3(.96422f, 1.0f, .82521f);
        return float3(dot(xyz, float3(3.1338561f, -1.6168667f, -.4906146f)),
                      dot(xyz, float3(-.9787684f, 1.9161415f, .0334540f)),
                      dot(xyz, float3(.0719453f, -.2289914f, 1.4052427f)));
    }

    kernel void material_print(texture2d<half, access::read_write> print [[texture(0)]],
                               texture2d<float, access::sample> field [[texture(1)]],
                               uint2 p [[thread_position_in_grid]]) {
        constexpr sampler smooth(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 uv = (float2(p) + .5f) / float2(print.get_width(), print.get_height());
        float3 delta = field.sample(smooth, uv).rgb;
        if (all(abs(delta) < .001f)) return;

        half4 original = print.read(p);
        float3 base = to_srgb(float3(original.rgb));
        // Fade before sRGB endpoints and leave margin for half-float rounding.
        float low = min(base.r, min(base.g, base.b));
        float high = max(base.r, max(base.g, base.b));
        float weight = smoothstep(.0015f, .006f, low) * (1.0f - smoothstep(.94f, .995f, high));
        if (weight == 0.0f) return;
        float3 change = linear_srgb(lab(base) + delta * weight) - base;
        float3 room = select(base - min(base, .0015f), max(base, .987f) - base, change > 0.0f);
        float3 fraction = room / max(abs(change), 1e-8f);
        float strength = clamp(min(fraction.r, min(fraction.g, fraction.b)), 0.0f, 1.0f);
        if (strength > 0.0f) print.write(half4(half3(to_rec2020(base + strength * change)), original.a), p);
    }
    """
}

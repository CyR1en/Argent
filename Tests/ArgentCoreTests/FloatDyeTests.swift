import CoreGraphics
import Foundation
import Metal
import Testing
@testable import ArgentCore

@Suite struct FloatDyeTests {
    static func ramp(_ gpu: GPU, width: Int = 1752, rows: Int = 2) throws -> LinearFrame {
        let texture = try gpu.makeTexture(width: width, height: rows)
        var values = [Float16](repeating: 1, count: width * rows * 4)
        for x in 0..<width {
            let light = Float16(0.18 * exp2(-0.25 + 0.5 * Double(x) / Double(width - 1)))
            for y in 0..<rows { for c in 0..<3 { values[(y * width + x) * 4 + c] = light } }
        }
        values.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(0, 0, width, rows), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: width * 8)
        }
        return LinearFrame(image: PooledTexture(unpooled: texture), decoderVersion: "float-dye-ramp", scale: 1)
    }

    static func pictureRow(_ texture: MTLTexture, gpu: GPU) throws -> [SIMD3<Int>] {
        let picture = try ImageEncoder(gpu: gpu).picture(texture, colorSpace: gpu.workingColorSpace, format: .tiff16, space: .sRGB)
        let data = try #require(picture.dataProvider?.data) as Data
        let channels = picture.bitsPerPixel / 16
        return data.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: UInt16.self)
            return (0..<picture.width).map { x in
                SIMD3(Int(UInt16(littleEndian: samples[x * channels])), Int(UInt16(littleEndian: samples[x * channels + 1])),
                      Int(UInt16(littleEndian: samples[x * channels + 2])))
            }
        }
    }

    static func levels(_ row: [SIMD3<Int>]) -> [(count: Int, largestStep: Int)] {
        (0..<3).map { c in
            let values = Set(row.map { $0[c] }).sorted()
            return (values.count, zip(values, values.dropFirst()).map { $1 - $0 }.max() ?? 0)
        }
    }

    static func stocks(_ ids: [String]) throws -> [Stock] {
        try [LightCompilerBaselineTests.toyStock()]
            + LightCompilerBaselineTests.bakedStocks.filter { ids.contains($0.lastPathComponent) }.map { try Stock.load(from: $0) }
    }

    @Test func theKernelsAreTodaysWithTheirHalfStoresTakenOut() throws {
        let text = try ShaderSource.floatDyeLibrary()
        let kernels = ShaderSource.floatDyeNegativeKernels + ShaderSource.floatDyePrintKernels + ShaderSource.floatDyeOpticalKernels
        for name in kernels {
            #expect(text.contains("kernel void \(ShaderSource.floatDyeName(name))("), "\(name)")
        }
        let today = [ShaderSource.toneBase, ShaderSource.lut3D, ShaderSource.printTone].joined(separator: "\n")
        #expect(!today.contains("_float_dyes"))
        let negative = try ShaderSource.floatDyeKernel("apply_lut3d", in: ShaderSource.lut3D)
        #expect(negative.contains("texture2d<float, access::write> outTexture [[texture(1)]]"))
        #expect(negative.contains("outTexture.write(float4(rgb, float(pixel.a)), gid);"))
        #expect(negative.contains("outTexture.write(float4(encoded, float(pixel.a)), gid); return;"))
        let toned = try ShaderSource.floatDyeKernel("apply_lut3d_toned", in: ShaderSource.printTone)
        #expect(toned.contains("outTexture.write(float4(rgb, float(localBase)), gid);"))
        let print = try ShaderSource.floatDyeKernel("apply_print_lut_sharpened_toned", in: ShaderSource.printTone)
        #expect(print.contains("float4 pixel = inTexture.read(gid);") && print.contains("print_tone_amounts(half4(pixel), toneTable, toneInfo)"))
        let masked = try ShaderSource.floatDyeMaskLibrary()
        for name in ShaderSource.floatDyeNegativeKernels {
            #expect(masked.contains("kernel void \(ShaderSource.floatDyeName(ShaderSource.localMaskName(name)))("), "\(name)")
        }
        let changed = ShaderSource.lut3D.replacingOccurrences(of: "outTexture.write(half4(half3(rgb), pixel.a), gid);",
                                                              with: "outTexture.write(half4(half3(rgb), 1.0h), gid);")
        #expect(throws: FloatDyeShaderError.self) { try ShaderSource.floatDyeKernel("apply_lut3d", in: changed) }
        let gpu = try GPU()
        #expect(!gpu.hasFloatDyePipelines)
        _ = try gpu.floatDyePipelines()
        _ = try gpu.floatDyeMaskPipelines()
        #expect(gpu.hasFloatDyePipelines)
    }

    @Test func aSixteenBitRenderKeepsTheShallowRampsLevels() throws {
        let gpu = try GPU()
        let least = ["light-toy": 190, "kodak-portra-400": 505, "argent-neutral": 505]
        for stock in try Self.stocks(["kodak-portra-400", "argent-neutral"]) {
            let renderer = try FilmRenderer(gpu: gpu, stock: stock)
            var counted: [DyeStorage: [(count: Int, largestStep: Int)]] = [:]
            for dyes in [DyeStorage.half, .float32] {
                let rendered = try renderer.render(try Self.ramp(gpu), settings: DevelopSettings(), dyes: dyes)
                counted[dyes] = Self.levels(try Self.pictureRow(rendered.image.texture, gpu: gpu))
            }
            let half = try #require(counted[.half]), float = try #require(counted[.float32])
            print("MEASURE \(stock.id) shallow ramp, distinct values R G B and largest step: half dyes "
                  + "\(half.map { "\($0.count)/\($0.largestStep)" }), 32-bit dyes \(float.map { "\($0.count)/\($0.largestStep)" })")
            for c in 0..<3 {
                #expect(float[c].count >= least[stock.id, default: .max], "\(stock.id) channel \(c): \(float[c])")
                #expect(float[c].count > half[c].count, "\(stock.id) channel \(c): \(float[c]) against \(half[c])")
                #expect(float[c].largestStep <= 32, "\(stock.id) channel \(c): \(float[c])")
            }
        }
    }

    @Test func thirtyTwoBitDyesPrintTheSamePicture() throws {
        let gpu = try GPU()
        let mask = try MaskSet(masks: [MaskRender.mask(MaskRender.linear(0, 0, 1, 1), ManualAdjustments(exposureEV: 0.6, highlights: -40),
                                                       balance: MaskBalance(warmth: 15, magenta: -10))])
        var worst: [String: (difference: Float, stock: String)] = [:]
        for stock in try [LightCompilerBaselineTests.toyStock()] + LightCompilerBaselineTests.bakedStocks.map({ try Stock.load(from: $0) }) {
            let renderer = try FilmRenderer(gpu: gpu, stock: stock)
            var paths: [(String, DevelopSettings)] = []
            let edit = try LightCompilerBaselineTests.edits()[0]
            let film = DevelopSettings(ratedAt: 200, labBalance: SIMD3(0.1, -0.05, 0.03), printExposure: 0.3, grain: 1, grainSeed: 37,
                                       halation: stock.halation != nil, sharpen: true, manual: edit, tone: LightCompilerBaselineTests.toneStep)
            paths.append(("plain", DevelopSettings()))
            paths.append(("film", film))
            var masked = DevelopSettings(halation: stock.halation != nil, manual: try ManualRenderSettings(
                adjustments: ManualAdjustments().settingMasks(mask), referenceStops: 0.3))
            paths.append(("masks", masked))
            masked.tone = LightCompilerBaselineTests.toneStep
            paths.append(("masks toned", masked))
            if stock.negativeCoordinateSpace == .layerLog {
                var optics = film
                optics.spatialOptics = true
                paths.append(("optics", optics))
            }
            for (path, settings) in paths {
                let half = MaskRender.read(try renderer.render(try LightCompilerBaselineTests.frame(gpu), settings: settings).image.texture)
                let float = MaskRender.read(try renderer.render(try LightCompilerBaselineTests.frame(gpu), settings: settings,
                                                                dyes: .float32).image.texture)
                let difference = zip(half, float).map { a, b -> Float in
                    let floor = SIMD3<Float>(repeating: 1e-3)
                    let ratio = pointwiseMax(a, floor) / pointwiseMax(b, floor)
                    return max(abs(log2(ratio.x)), abs(log2(ratio.y)), abs(log2(ratio.z)))
                }.max() ?? 0
                if difference > worst[path]?.difference ?? -1 { worst[path] = (difference, stock.id) }
                #expect(difference < 0.05, "\(stock.id) \(path): \(difference) stops")
            }
        }
        print("MEASURE 32-bit against half-float dye amounts, largest difference in stops by path: "
              + worst.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value.difference) (\($0.value.stock))" }.joined(separator: ", "))
    }

    @Test func aWholeFrameMaskEqualsThePanelInThirtyTwoBitDyes() throws {
        let gpu = try GPU()
        for stock in try MaskRender.stocks() {
            let renderer = try FilmRenderer(gpu: gpu, stock: stock)
            for stops in [Float(-1), 1, 3] {
                let panel = try MaskRender.manual(ManualAdjustments(exposureEV: stops), reference: 0.3)
                let mask = try MaskRender.manual(masks: [MaskRender.mask(MaskRender.everywhere, ManualAdjustments(exposureEV: stops))],
                                                 reference: 0.3)
                for film in [false, true] {
                    func settings(_ manual: ManualRenderSettings) -> DevelopSettings {
                        DevelopSettings(ratedAt: 200, labBalance: SIMD3(0.1, -0.05, 0.03), printExposure: 0.3, grain: film ? 1 : 0, grainSeed: 37,
                                        halation: film, sharpen: film, manual: manual, tone: film ? LightCompilerBaselineTests.toneStep : .identity)
                    }
                    let frame = { try MaskRender.frame(gpu, LightToneFrame.pixels(), width: LightToneFrame.width) }
                    let a = MaskRender.bits(try renderer.render(try frame(), settings: settings(panel), dyes: .float32).image.texture)
                    let b = MaskRender.bits(try renderer.render(try frame(), settings: settings(mask), dyes: .float32).image.texture)
                    let difference = MaskRender.difference(a, b)
                    #expect(difference.count == 0, "\(stock.id) \(stops) film \(film): \(difference)")
                }
            }
        }
    }
}

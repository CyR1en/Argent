import Foundation
import Metal
import Testing
import simd

@testable import ArgentCore

/// The native capture light remains the stock's native transform. The other lights now
/// use signed unit-row fits. Archived revisions keep the transforms they shipped with.
@Suite(.serialized) struct CaptureLightNativeTests {
    /// Every bundled stock with capture lights, as `argent_bake bake --all` writes them.
    private static let captureStocks = [
        "cinestill-800t", "fujifilm-c200", "fujifilm-pro-400h", "fujifilm-superia-400", "kodak-colorplus-200",
        "kodak-ektar-100", "kodak-gold-200", "kodak-portra-160", "kodak-portra-160-natural", "kodak-portra-400",
        "kodak-portra-800", "kodak-ultramax-400", "kodak-vision3-500t", "kodak-vision3-500t-cinema",
    ]

    private static func bakedStock(_ id: String) -> URL? {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let folder = root.appendingPathComponent("build/stocks/\(id)")
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(Stock.manifestName)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["schema"] as? Int) == 3 else { return nil }
        return folder
    }

    private static var hasBakedStocks: Bool { captureStocks.allSatisfy { bakedStock($0) != nil } }

    /// A layer-log stock on a 5^3 negative and print with a native D55 light and a tungsten one. With
    /// `nativeIsTransform` the D55 entry is the exposure transform itself, as every stock is baked now; without it the
    /// entry is a matrix of its own, as the archived 2026-12-06-schema3 stocks carry.
    static func stock(nativeIsTransform: Bool) throws -> Stock {
        let encoding = LogEncoding(stopsBelowMidGray: 12, stopsAboveMidGray: 11, midGray: 0.18)
        let ramp = LUT3D.identity(size: 5)
        let negative = try LUT3D.parseBinary(
            LUT3D.parseCube("DOMAIN_MIN -12 -12 -12\nDOMAIN_MAX 11 11 11\n" + ramp.cubeText(title: "negative")).binaryData(),
            encoding: encoding)
        let transform = ExposureTransform(rows: [SIMD3(1.55, -0.68, 0.13), SIMD3(-0.03, 0.88, 0.15), SIMD3(0.01, 0, 0.99)],
                                          nativeReferenceGray: SIMD3(1, 1, 1))
        let native = CaptureResponse.IlluminantTransform(
            displayName: "D55", matrix: nativeIsTransform ? transform.matrix : matrix_identity_float3x3,
            targetGain: SIMD3(repeating: 1), cameraGray: transform.nativeReferenceGray)
        let tungsten = CaptureResponse.IlluminantTransform(
            displayName: "Tungsten 3200 K", matrix: transform.matrix, targetGain: SIMD3(0.7, 0.45, 0.2),
            cameraGray: SIMD3(1.29, 0.92, 0.47))
        return Stock(id: "capture-fixture", displayName: "Capture Fixture", modelledFilm: "Synthetic 400",
                     status: "datasheet", boxSpeed: 400, densityRange: 2.5, exposurePerUnit: SIMD3(0.8, 0.82, 0.79),
                     negative: negative, print: ramp, manifestSchema: 3, emulationRevision: "capture-fixture",
                     negativeCoordinateSpace: .layerLog, exposureTransform: transform, printMedium: .reflection,
                     captureResponse: CaptureResponse(nativeIlluminant: "daylight",
                                                      illuminants: ["daylight": native, "tungsten-3200k": tungsten]))
    }

    /// Scene colours from deep shadow to past the shoulder: grays, primaries, skin and foliage.
    private func frame(_ gpu: GPU) throws -> LinearFrame {
        let colours: [SIMD3<Float>] = [
            SIMD3(0.18, 0.18, 0.18), SIMD3(0.01, 0.01, 0.01), SIMD3(2.9, 2.9, 2.9), SIMD3(0.42, 0.29, 0.22),
            SIMD3(0.21, 0.13, 0.09), SIMD3(0.08, 0.15, 0.05), SIMD3(0.5, 0.05, 0.04), SIMD3(0.03, 0.06, 0.45),
        ]
        let w = colours.count, h = 3
        let t = try gpu.makeTexture(width: w, height: h)
        var values = [SIMD4<Float16>]()
        for y in 0..<h {
            for p in colours {
                let q = p * exp2(Float(y * 2 - 2))
                values.append(SIMD4(Float16(q.x), Float16(q.y), Float16(q.z), 1))
            }
        }
        t.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: values, bytesPerRow: w * 8)
        return LinearFrame(image: PooledTexture(unpooled: t), decoderVersion: "fixture", scale: 1)
    }

    /// The rendered halves of `stock` under each capture light id, `nil` first.
    private func renders(_ stock: Stock, lights: [String?]) throws -> [[Float16]] {
        let gpu = try GPU()
        let renderer = try FilmRenderer(gpu: gpu, stock: stock)
        let f = try frame(gpu)
        return try lights.map { light in
            var settings = DevelopSettings()
            settings.captureIlluminantID = light
            return ExposureAnalyzer.pixels(of: try renderer.render(f, settings: settings).image.texture)
        }
    }

    @Test func skippingInRangeLayerDivisionsPreservesTheCommonExposureScale() throws {
        let s = try Self.stock(nativeIsTransform: true)
        let rays: [SIMD3<Float>] = [
            .zero, .one, SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1),
            SIMD3(0.6, 0.15, 0.9), SIMD3(-0.05, 0.21, 0.12), SIMD3(1, 0.9999999, 0.99)
        ]
        for light in [nil, "daylight", "tungsten-3200k"] as [String?] {
            let full = LayerExposureParameters(stock: s, illuminantID: light)
            let fast = LayerExposureFast(stock: s, illuminantID: light)
            for ray in rays {
                for stops in stride(from: -48, through: 24, by: 1) {
                    let rgb = ray * (0.18 * exp2(Float(stops)))
                    let exposure = full.exposure(compressed: rgb, gain: 1)
                    #expect(fast.address(exposed: rgb) == full.address(exposure, lut: s.negative))
                }
            }
        }
    }

    @Test func theNativeLightIsNoLightWhereItsEntryIsTheNativeTransform() throws {
        let stock = try Self.stock(nativeIsTransform: true)
        #expect(stock.captureIlluminant("daylight") == nil && stock.captureTransform("daylight") == nil)
        #expect(stock.captureIlluminant(nil) == nil && stock.captureIlluminant("sodium") == nil)
        #expect(stock.captureIlluminant("tungsten-3200k") == "tungsten-3200k")
        #expect(LayerExposureParameters(stock: stock, illuminantID: "daylight") == LayerExposureParameters(stock: stock, illuminantID: nil))
        #expect(LayerExposureParameters(stock: stock, illuminantID: "tungsten-3200k") != LayerExposureParameters(stock: stock, illuminantID: nil))

        // An archived revision whose native entry is a matrix of its own renders that entry, as it was released.
        let archived = try Self.stock(nativeIsTransform: false)
        #expect(archived.captureIlluminant("daylight") == "daylight")
        #expect(archived.captureTransform("daylight")?.matrix == matrix_identity_float3x3)
        #expect(LayerExposureParameters(stock: archived, illuminantID: "daylight") != LayerExposureParameters(stock: archived, illuminantID: nil))
    }

    @Test func theNativeLightRendersTheSameHalvesAsNoLight() throws {
        let current = try renders(Self.stock(nativeIsTransform: true), lights: [nil, "daylight", "tungsten-3200k"])
        #expect(current[1] == current[0])
        #expect(current[2] != current[0])
        let archived = try renders(Self.stock(nativeIsTransform: false), lights: [nil, "daylight"])
        #expect(archived[1] != archived[0])
    }

    @Test(.enabled(if: Self.hasBakedStocks)) func everyBakedStocksNativeLightIsNoLight() throws {
        for id in Self.captureStocks {
            let stock = try Stock.load(from: try #require(Self.bakedStock(id)))
            let response = try #require(stock.captureResponse)
            let native = response.nativeIlluminant
            #expect(stock.captureIlluminant(native) == nil, "\(id)")
            #expect(LayerExposureParameters(stock: stock, illuminantID: native)
                    == LayerExposureParameters(stock: stock, illuminantID: nil), "\(id)")
            let lights = [nil, native] + response.illuminants.keys.filter { $0 != native }.sorted()
            let halves = try renders(stock, lights: lights)
            #expect(halves[1] == halves[0], "\(id)")
            let base = try #require(stock.exposureTransform?.matrix)
            #expect(response.illuminants[native]?.matrix == base)
            for (key, light) in response.illuminants {
                // A gray card through the actual float32 matrix exposes every layer at its physical gain.
                let gray = SIMD3<Float>(repeating: 0.18) * light.cameraGray
                let exposed = light.targetGain * (light.matrix * (gray / light.cameraGray))
                #expect(simd_distance(exposed, 0.18 * light.targetGain) < 1e-6, "\(id) \(key)")
                #expect(light.matrix.determinant > 0)
            }
            #expect(Set(halves.dropFirst(2)).count == halves.count - 2, "\(id)")
        }
    }
}

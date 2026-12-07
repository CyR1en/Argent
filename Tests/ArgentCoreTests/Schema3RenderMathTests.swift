import Foundation
import Metal
import Testing
import simd

@testable import ArgentCore

@Suite(.serialized) struct Schema3RenderMathTests {
    private static let requiredRealStocks = ["kodak-portra-400", "kodak-vision3-500t", "cinestill-800t", "fujifilm-pro-400h"]

    private static func stockDirectory(_ id: String) -> URL? {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        for relative in ["build/stocks/\(id)", "bake/.build/schema3-stocks/\(id)"] {
            let candidate = root.appendingPathComponent(relative)
            let manifest = candidate.appendingPathComponent(Stock.manifestName)
            guard let data = try? Data(contentsOf: manifest),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (object["schema"] as? Int) == 3 else { continue }
            return candidate
        }
        return nil
    }

    private static var hasBakedSchema3Stocks: Bool {
        requiredRealStocks.allSatisfy { stockDirectory($0) != nil }
    }

    private func stock(_ id: String) throws -> Stock {
        guard let directory = Self.stockDirectory(id) else {
            throw StockError.badValue("baked Schema 3 stock \(id) is not present")
        }
        return try Stock.load(from: directory)
    }

    private func frame(
        _ gpu: GPU, _ w: Int, _ h: Int, scale: Float = 1,
        pixel: (Int, Int) -> SIMD3<Float>
    ) throws -> LinearFrame {
        let t = try gpu.makeTexture(width: w, height: h)
        var values = [SIMD4<Float16>]()
        for y in 0..<h {
            for x in 0..<w {
                let p = pixel(x, y)
                values.append(SIMD4(Float16(p.x), Float16(p.y), Float16(p.z), 1))
            }
        }
        t.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: values, bytesPerRow: w * 8)
        return LinearFrame(image: PooledTexture(unpooled: t), decoderVersion: "fixture", scale: scale)
    }

    private func read(_ t: MTLTexture) -> [SIMD3<Float>] {
        let values = ExposureAnalyzer.pixels(of: t)
        return stride(from: 0, to: values.count, by: 4).map {
            SIMD3(Float(values[$0]), Float(values[$0 + 1]), Float(values[$0 + 2]))
        }
    }

    private func complete(_ cb: MTLCommandBuffer) throws {
        cb.commit()
        cb.waitUntilCompleted()
        if let error = cb.error { throw error }
    }

    private func probe(_ gpu: GPU, body: String) throws -> MTLComputePipelineState {
        let source = [ShaderSource.toneBase, ShaderSource.lut3D, ShaderSource.printTone, body].joined(separator: "\n")
        let lib = try gpu.device.makeLibrary(source: source, options: nil)
        return try gpu.device.makeComputePipelineState(function: try #require(lib.makeFunction(name: "probe")))
    }

    @Test func binaryTrailerAndSingleNormalizationOnMetal() throws {
        let gpu = try GPU()
        let id = LUT3D.identity(size: 2)
        let cube = try LUT3D.parseCube("DOMAIN_MIN -12 -12 -12\nDOMAIN_MAX 11 11 11\n" + id.cubeText(title: "domain"))
        let lut = try LUT3D.parseBinary(cube.binaryData())
        #expect(lut.binaryData().count == id.binaryData().count + 24)
        let pipe = try probe(
            gpu,
            body: """
                kernel void probe(device float4 *out [[buffer(0)]], constant LUTParams &p [[buffer(1)]],
                                  texture3d<half,access::read> lut [[texture(0)]], uint i [[thread_position_in_grid]]) {
                    float3 e=.18f*exp2(float3(-12,0,11))*exp2(float(i));
                    float3 uv=unit_lut_domain(layer_address(e,p),p.domainMin.xyz,p.domainMax.xyz);
                    out[i]=float4(sample_tetrahedral(lut,uv,p.lutSize),1);
                }
                """)
        let values = try #require(gpu.device.makeBuffer(length: 32))
        let cb = try #require(gpu.queue.makeCommandBuffer())
        let e = try #require(cb.makeComputeCommandEncoder())
        var p = lut.params
        e.setComputePipelineState(pipe)
        e.setBuffer(values, offset: 0, index: 0)
        e.setBytes(&p, length: MemoryLayout<LUTParams>.stride, index: 1)
        e.setTexture(try lut.makeTexture(device: gpu.device), index: 0)
        e.dispatchPixels(pipe, width: 2, height: 1)
        e.endEncoding()
        try complete(cb)
        let v = values.contents().assumingMemoryBound(to: SIMD4<Float>.self)
        #expect(simd_distance(v[0], SIMD4(0, 12 / 23, 1, 1)) < 1e-6)
        #expect(v[1] == v[0])
    }

    @Test(.enabled(if: Self.hasBakedSchema3Stocks), arguments: ["kodak-portra-400", "kodak-vision3-500t"])
    func nativeAndCaptureRayAndRealPrint(_ id: String) throws {
        let s = try stock(id)
        let gpu = try GPU()
        let render = try FilmRenderer(gpu: gpu, stock: s)
        let patch = SIMD3<Float>(0.1875, 0.15625, 0.125)
        for light in [nil, "led-warm", "tungsten-3200k"] as [String?] {
            var settings = DevelopSettings()
            settings.captureIlluminantID = light
            let p = LayerExposureParameters(stock: s, illuminantID: light)
            #expect(simd_distance(p.exposure(compressed: 0.18 * p.cameraGray, gain: 1), 0.18 * p.targetGain) < 2e-6)
            let f = try frame(gpu, 1, 1) { _, _ in patch }
            let actual = try read(render.render(f, settings: settings).image.texture)[0]
            let predicted = try PrintPatchResponse(stock: s, settings: settings).sample(patch, baseStops: 0).rgb
            print("real \(id) \(light ?? "native") CPU=\(predicted) Metal=\(actual)")
            #expect(simd_abs(predicted - actual).max() < 1e-4)
        }
    }

    @Test(.enabled(if: Self.hasBakedSchema3Stocks)) func overflowAndFlatHalationOnRealNegative() throws {
        let s = try stock("kodak-portra-400")
        let gpu = try GPU()
        let r = try FilmRenderer(gpu: gpu, stock: s)
        var settings = DevelopSettings(ratedAt: 200, halation: true)
        settings.manual = try ManualRenderSettings(adjustments: ManualAdjustments(exposureEV: 5), referenceStops: 0)
        let f = try frame(gpu, 31, 19) { x, _ in SIMD3(repeating: x < 15 ? 0 : 0.18 * 4096) }
        for rating: Float in [200, 50] {
            settings.ratedAt = rating
            for spatial in [true, false] {
                settings.spatialOptics = spatial
                let pixels = try read(r.render(f, settings: settings).image.texture)
                #expect(pixels.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite })
                #expect(pixels[30].x > pixels[0].x)
            }
        }
        settings = DevelopSettings(halation: true)
        settings.sceneInputStops = 12
        let scaled = try read(r.render(f, settings: settings, inPlace: true).image.texture)
        settings.sceneInputStops = nil
        settings.ratedAt = s.boxSpeed / 4096
        let rated = try read(r.render(f, settings: settings).image.texture)
        #expect(scaled == rated)
        for ev in 2...6 {
            let flat = try frame(gpu, 33, 27) { _, _ in SIMD3(repeating: 0.18 * exp2(Float(ev))) }
            let off = try read(r.render(flat, settings: .init()).image.texture)[0]
            let on = try read(r.render(flat, settings: .init(halation: true)).image.texture)
            print("flat EV=\(ev) on=\(on[0]) off=\(off)")
            for c in 0..<3 { #expect(on.allSatisfy { abs($0[c] - off[c]) <= 2 * Float(Float16(off[c]).ulp) }) }
        }
    }

    @Test(.enabled(if: Self.hasBakedSchema3Stocks)) func adjointHalationConservesEdgeImpulseAndDCOnOddPyramid() throws {
        let gpu = try GPU()
        let field = try HalationField(gpu: gpu)
        let w = 1024
        let h = 683
        let source = try stock("cinestill-800t").halation!
        let probe = try probe(
            gpu,
            body: """
                kernel void probe(texture2d<float,access::read> coarse [[texture(0)]],
                                  device float *out [[buffer(0)]], constant int2 &size [[buffer(1)]], uint2 id [[thread_position_in_grid]]) {
                    out[id.y*size.x+id.x]=layer_up(coarse,id,size).x;
                }
                """)
        for gate: Float in [36_000, 56_000, 70_000] {
            for flat in [false, true] {
                let input = try frame(gpu, w, h) { x, y in SIMD3(repeating: flat || (x == w - 1 && y == h - 1) ? 4 : 0)
                }
                let cb = try #require(gpu.queue.makeCommandBuffer())
                let result = try field.returnedExposure(
                    from: input.texture, scale: 1, gate: gate, halation: source, into: cb)
                let values = try #require(gpu.device.makeBuffer(length: w * h * 4))
                let e = try #require(cb.makeComputeCommandEncoder())
                var size = SIMD2(Int32(w), Int32(h))
                e.setComputePipelineState(probe)
                e.setTexture(result.texture, index: 0)
                e.setBuffer(values, offset: 0, index: 0)
                e.setBytes(&size, length: 8, index: 1)
                e.dispatchPixels(probe, width: w, height: h)
                e.endEncoding()
                try complete(cb)
                let data = UnsafeBufferPointer(
                    start: values.contents().assumingMemoryBound(to: Float.self), count: w * h)
                let reference = Double(4 - 0.18 * exp2(source.thresholdStops))
                let mass = data.reduce(0.0) { $0 + Double($1) }
                let error = abs(mass / (reference * Double(flat ? w * h : 1)) - 1)
                #expect(error < 1e-5)
                #expect(data.min()! >= 0)
                if flat {
                    #expect(data.max()! - data.min()! < 1e-5)
                } else {
                    #expect(data[w * (h - 1) + w - 2] * result.transport.x > 0)
                }
                #expect(result.allocatedBytes <= Int(18.5 * 1_048_576))
                print(
                    "halo gate=\(gate) flat=\(flat) bytes=\(result.allocatedBytes) relativeMassError=\(error) min=\(data.min()!)"
                )
            }
        }
    }

    @Test func exactSquareAndCircularApertures() {
        let diameters = [6.5, 15.0]
        let weights = diameters.map { GrainModel.diskVariance(diameter: $0) }
        for gate in [24_000.0, 36_000, 56_000, 70_000] {
            let terms = zip(diameters, weights).map {
                pow(GrainModel.apertureRatio(diameter: $0.0, pitch: gate / 1e12), 2) * $0.1
            }
            #expect(abs(sqrt(terms.reduce(0, +) / weights.reduce(0, +)) - 4.831158) < 1e-6)
        }
    }

    @Test func positiveGammaMomentsAndContinuityOnMetal() throws {
        let gpu = try GPU()
        let count = 131072
        let pipe = try probe(
            gpu,
            body: """
                kernel void probe(device float4 *out [[buffer(0)]],uint i [[thread_position_in_grid]]) {
                    float z=cloud_innovation(int2(i,0),157).r;
                    out[i]=float4(cloud_positive(1.f,.99999f,z),cloud_positive(1.f,1.00001f,z),
                                  cloud_positive(1.f,1.6f,z),cloud_positive(0.f,1.f,z));
                }
                """)
        let data = try #require(gpu.device.makeBuffer(length: count * 16))
        let cb = try #require(gpu.queue.makeCommandBuffer())
        let e = try #require(cb.makeComputeCommandEncoder())
        e.setComputePipelineState(pipe)
        e.setBuffer(data, offset: 0, index: 0)
        e.dispatchPixels(pipe, width: count, height: 1)
        e.endEncoding()
        try complete(cb)
        let rows = UnsafeBufferPointer(start: data.contents().assumingMemoryBound(to: SIMD4<Float>.self), count: count)
        var sum = SIMD3<Double>.zero
        var squares = sum
        var jump: Float = 0
        var minimum: Float = 0
        for r in rows {
            jump = max(jump, abs(r.x - r.y))
            minimum = min(minimum, r.min())
            let v = SIMD3(Double(r.x), Double(r.y), Double(r.z))
            sum += v
            squares += v * v
        }
        let mean = sum / Double(count)
        let variance = squares / Double(count) - mean * mean
        #expect(minimum == 0 && rows.allSatisfy { $0.w == 0 })
        #expect(jump < 0.0008 && simd_abs(mean - 1).max() < 0.02)
        #expect(simd_abs(variance / SIMD3(1, 1, 2.56) - 1).max() < 0.045)
        print("gamma means=\(mean) variances=\(variance) maxJoinDelta=\(jump)")
    }

    @Test(.enabled(if: Self.hasBakedSchema3Stocks)) func aperiodicPrintedGrainAndPreviewRMS() throws {
        let s = try stock("kodak-portra-400")
        let gpu = try GPU()
        let r = try FilmRenderer(gpu: gpu, stock: s)
        let w = 2304
        let h = 96
        let settings = DevelopSettings(grain: 1, grainSeed: 732541)
        let f = try frame(gpu, w, h) { _, _ in SIMD3(repeating: 0.125) }
        let develop = try r.render(f, settings: settings)
        let v = read(develop.image.texture).map { Double($0.y) }
        let m = v.reduce(0, +) / Double(v.count)
        for lag in [1021, 1024] {
            var cross = 0.0
            var power = 0.0
            for y in 0..<h {
                for x in 0..<(w - lag) {
                    let a = v[y * w + x] - m
                    cross += a * (v[y * w + x + lag] - m)
                    power += a * a
                }
            }
            print("grain lag=\(lag) correlation=\(cross/power)")
            #expect(abs(cross / power) < 0.015)
        }
        let preview = try frame(gpu, w / 3, h / 3, scale: 1 / 3) { _, _ in SIMD3(repeating: 0.125) }
        let actual = try read(r.render(preview, settings: settings).image.texture)
        let resized = try read(AreaResize(gpu: gpu).resized(develop.image.texture, scale: 1 / 3).texture)
        func rms(_ rgb: [SIMD3<Float>]) -> Double {
            let l = rgb.map { 116 * cbrt(Double(simd_dot($0, Rec2020.luma))) - 16 }
            let mean = l.reduce(0, +) / Double(l.count)
            return sqrt(l.reduce(0) { $0 + pow($1 - mean, 2) } / Double(l.count))
        }
        let ratio = rms(actual) / rms(resized)
        print("printed L* grain RMS preview/develop=\(ratio)")
        #expect((0.955...1.047).contains(ratio))
    }

    @Test(.enabled(if: Self.hasBakedSchema3Stocks)) func opticalFIRTransferAndBoundedAdjacency() throws {
        let gpu = try GPU()
        let o = try stock("kodak-portra-400").optics!
        let w = 1024
        let h = 257
        let period = 16
        let pitch: Float = 5
        let omega = 2 * Float.pi / Float(period)
        for s in [0.01, 0.3, 0.79, 1.0, 12.0] as [Float] {
            let taps = EmulsionFilter.taps(sigma: s)
            #expect(taps.min()! >= 0 && abs(2 * taps.reduce(0, +) - taps[0] - 1) < 1e-6)
        }
        for ev: Float in [0, 3] {
            let base = 0.18 * exp2(ev)
            let amp = base * 0.05
            let f = try frame(gpu, w, h) { x, _ in SIMD3(repeating: base + amp * cos(omega * Float(x))) }
            let cb = try #require(gpu.queue.makeCommandBuffer())
            try EmulsionFilter.apply(o, adjacency: false, pitch: pitch, to: f.texture, gpu: gpu, into: cb)
            try complete(cb)
            let row = Array(read(f.texture)[(128 * w)..<(129 * w)])
            let gain =
                (64..<(w - 64)).reduce(Float(0)) { $0 + (row[$1].x - base) * cos(omega * Float($1)) } * 2
                / Float(w - 128) / amp
            let s = o.turbidity.sigmaUm.x / pitch
            let q = o.turbidity.wideWeight.x
            let ideal =
                (1 - q) * exp(-0.5 * pow(omega * s, 2)) + q * exp(-0.5 * pow(omega * o.turbidity.wideRatio * s, 2))
            print("optical grating EV=\(ev) measured=\(gain) analytic=\(ideal)")
            #expect(abs(gain - ideal) < 0.011)
        }
        let edge = try frame(gpu, w, h) { _, y in SIMD3(repeating: y < 128 ? 0 : 1) }
        let cb = try #require(gpu.queue.makeCommandBuffer())
        try EmulsionFilter.apply(o, adjacency: true, pitch: pitch, to: edge.texture, gpu: gpu, into: cb)
        try complete(cb)
        print("edge min \(read(edge.texture).map(\.x).min()!) max \(read(edge.texture).map(\.x).max()!)")
        #expect(read(edge.texture).allSatisfy { $0.min() >= 0 && $0.max() <= 1 })
        let scene = try frame(gpu, w, h) { _, y in SIMD3(repeating: 0.18 * exp2(y < 128 ? -8 : 3)) }
        let negative = try gpu.texturePool.acquire(width: w, height: h)
        let renderer = try FilmRenderer(gpu: gpu, stock: stock("kodak-portra-400"))
        var settings = DevelopSettings(halation: true)
        settings.spatialOptics = true
        _ = try renderer.render(scene, settings: settings, densities: negative)
        let dyes = read(negative.texture)
        #expect(dyes.allSatisfy { $0.min() >= 0 && $0.max() <= 1 })
        #expect(dyes[0].max() < dyes.last!.min())
    }

    @Test(.enabled(if: Self.hasBakedSchema3Stocks)) func warmShadowGrainOn120MatchesFractionallyResizedPrint() throws {
        let gpu = try GPU()
        let renderer = try FilmRenderer(gpu: gpu, stock: stock("fujifilm-pro-400h"))
        let w = 901
        let h = 249
        let scale = 0.377
        let size = AreaResize.size(width: w, height: h, scale: scale)
        let patch = SIMD3<Float>(repeating: 0.18 / 8)
        let full = try frame(gpu, w, h) { _, _ in patch }
        let small = try frame(gpu, size.width, size.height, scale: Float(scale)) { _, _ in patch }
        let window = try FilmGrainWindow(x: 0, y: 0, width: w, height: h, fullLongSide: w)
        let resize = try AreaResize(gpu: gpu)
        var settings = DevelopSettings(grainSeed: 5478)
        settings.filmFormat = .mm120
        func lightness(_ v: SIMD3<Float>) -> Double {
            let y = Double(simd_dot(v, Rec2020.luma))
            return y > 216.0 / 24389 ? 116 * cbrt(y) - 16 : 24389.0 / 27 * y
        }
        func values(amount: Float) throws -> (develop: [Double], preview: [Double]) {
            settings.grain = amount
            let large = try renderer.render(full, settings: settings)
            let reduced = try resize.resized(large.image.texture, scale: scale)
            let draft = try renderer.render(small, settings: settings, grainWindow: window)
            return (read(reduced.texture).map(lightness), read(draft.image.texture).map(lightness))
        }
        func moments(_ on: [Double], _ off: [Double]) -> (Double, Double) {
            let delta = zip(on, off).map(-)
            let mean = delta.reduce(0, +) / Double(delta.count)
            let rms = sqrt(delta.reduce(0) { $0 + pow($1 - mean, 2) } / Double(delta.count))
            return (mean, rms)
        }
        let off = try values(amount: 0)
        let on = try values(amount: 1)
        let (m, rms) = moments(on.develop, off.develop)
        let (p, prms) = moments(on.preview, off.preview)
        print("Pro 400H 120 –3 EV printed grain RMS ratio=\(prms/rms) mean difference=\(p-m) L*")
        #expect((0.955...1.047).contains(prms / rms) && abs(m - p) < 0.01)
    }

    @Test(.enabled(if: Self.hasBakedSchema3Stocks)) func combinedTransferAgainstPortraDatasheetGratings() throws {
        let gpu = try GPU()
        let optics = try stock("kodak-portra-400").optics!
        // Kodak E-4050 p.4, digitized from the RGB curves at 12.5, 25, and 50 cycles/mm.
        let published: [SIMD3<Float>] = [
            SIMD3(1.0307556, 1.170762, 1.1079237),
            SIMD3(0.7615050, 1.0261894, 0.9641133),
            SIMD3(0.3976783, 0.6176790, 0.6498786),
        ]
        for (period, chart) in zip([32, 16, 8], published) {
            let phase = 2 * Float.pi / Float(period)
            let pitch: Float = 2.5
            let amplitude: Float = 0.03125
            let f = try frame(gpu, 1024, 1) { x, _ in SIMD3(repeating: 0.5 + amplitude * cos(phase * Float(x))) }
            let cb = try #require(gpu.queue.makeCommandBuffer())
            try EmulsionFilter.apply(optics, adjacency: false, pitch: pitch, to: f.texture, gpu: gpu, into: cb)
            try EmulsionFilter.apply(optics, adjacency: true, pitch: pitch, to: f.texture, gpu: gpu, into: cb)
            try complete(cb)
            let output = read(f.texture)
            var gain = SIMD3<Float>.zero
            for x in 128..<896 { gain += (output[x] - 0.5) * cos(phase * Float(x)) }
            gain *= 2 / (768 * amplitude)
            let s = optics.turbidity.sigmaUm / pitch
            let q = optics.turbidity.wideWeight
            let b = optics.adjacency.radiusUm / pitch
            func transfer(_ sigma: SIMD3<Float>) -> SIMD3<Float> {
                SIMD3((0..<3).map { exp(-0.5 * pow(phase * sigma[$0], 2)) })
            }
            let optical = (1 - q) * transfer(s) + q * transfer(s * optics.turbidity.wideRatio)
            let chemical = 1 + optics.adjacency.gain * (transfer(optics.adjacency.narrowRatio * b) - transfer(b))
            let analytic = optical * chemical
            let cycles = 1000 / (pitch * Float(period))
            print("Portra MTF \(cycles) cy/mm measured=\(gain) chart=\(chart) model=\(analytic)")
            #expect(simd_abs(gain - analytic).max() < 0.01)
            #expect(simd_abs(gain - chart).max() < 0.055)
        }
    }

    @Test func paperCurvesSpeedsAndPushContrast() throws {
        for paper in BWPaper.allCases {
            #expect(paper.densities.count * 4 == 28672)
            let ranges = paper.isoRange
            #expect(zip(ranges, ranges.dropFirst()).allSatisfy(>))
            for g in 0..<7 {
                let row = paper.densities[g * 1024..<(g + 1) * 1024]
                #expect(zip(row, row.dropFirst()).allSatisfy(<=))
                #expect(row.last! > 2)
                func logH(_ d: Float) -> Float {
                    let upper = row.firstIndex(where: { $0 >= d })!
                    let lower = max(row.startIndex, upper - 1)
                    let portion = (d - row[lower]) / max(1e-12, row[upper] - row[lower])
                    return -1.5 + 4 * (Float(lower - row.startIndex) + portion) / 1023
                }
                let base = row.first!
                let top = row.last!
                let measured = 100 * (logH(base + 0.9 * (top - base)) - logH(base + 0.04))
                #expect(abs(measured - Float(ranges[g])) < 2)
                #expect(abs(logH(base + 0.6) - log10(1000 / Float(paper.isoSpeed[g]))) < 0.006)
            }
        }
        let s = MonochromeFilm.triX.stock()
        let slopes = try [nil, "push-1", "push-2"].map { id -> Float in
            let v = try s.resolved(processID: id, printMediumID: nil)
            return v.sampleNegative(scene: SIMD3(repeating: 0.36), settings: .init()).x
                - v.sampleNegative(scene: SIMD3(repeating: 0.09), settings: .init()).x
        }
        #expect(slopes[0] < slopes[1] && slopes[1] < slopes[2])
    }

    @Test func gratingRespondsToTheActiveHalationKnee() throws {
        let gpu = try GPU()
        let field = try HalationField(gpu: gpu)
        let w = 512
        let h = Stock.Halation(strength: 0.2, greenShare: 0.3, radiusMicrometres: 180, thresholdStops: 2)
        let pipe = try probe(
            gpu,
            body: """
                kernel void probe(texture2d<float,access::read> src [[texture(0)]],texture2d<float,access::read> halo [[texture(1)]],
                                  constant LUTParams &p [[buffer(0)]],device float *out [[buffer(1)]],uint2 i [[thread_position_in_grid]]) {
                    float2 v=layer_up(halo,i,int2(src.get_width(),src.get_height()));
                    out[i.x]=.18f*exp2(layer_return_address(src.read(i).rgb,v,p).x);
                }
                """)
        for ev: Float in [0, 2, 3] {
            let base = 0.18 * exp2(ev)
            let amplitude = base / 64
            let f = try frame(gpu, w, 1) { x, _ in
                SIMD3(repeating: base + (x.isMultiple(of: 2) ? amplitude : -amplitude))
            }
            let cb = try #require(gpu.queue.makeCommandBuffer())
            let halo = try field.returnedExposure(from: f.texture, scale: 1, gate: 36000, halation: h, into: cb)
            var p = LUT3D.identity().params
            p.domainMax = SIMD4(repeating: 11)
            p.domainMin = SIMD4(repeating: -12)
            p.layer.mode = 1
            p.layer.transport = halo.transport
            let out = try #require(gpu.device.makeBuffer(length: w * 4))
            let e = try #require(cb.makeComputeCommandEncoder())
            e.setComputePipelineState(pipe)
            e.setTexture(f.texture, index: 0)
            e.setTexture(halo.texture, index: 1)
            e.setBytes(&p, length: MemoryLayout<LUTParams>.stride, index: 0)
            e.setBuffer(out, offset: 0, index: 1)
            e.dispatchPixels(pipe, width: w, height: 1)
            e.endEncoding()
            try complete(cb)
            let v = out.contents().assumingMemoryBound(to: Float.self)
            let response = (v[200] - v[201]) / (Float(Float16(base + amplitude)) - Float(Float16(base - amplitude)))
            let expected: Float = 1 - halo.transport.x * (ev == 0 ? 0 : ev == 2 ? 0.5 : 1)
            #expect(abs(response - expected) < 0.001)
            print("halation grating EV=\(ev) measured=\(response) analytic=\(expected)")
        }
    }

    @Test(.enabled(if: Self.hasBakedSchema3Stocks)) func splitPaperExposesBeforeGlareAndCompensatesAfterwards() throws {
        let gpu = try GPU()
        let dyeToPaper = try LUT3D(size: 2, values: LUT3D.gridValues(size: 2) { SIMD3(repeating: 6) - $0 })
        let paper = try LUT3D.parseCube(
            "DOMAIN_MIN 3 3 3\nDOMAIN_MAX 7 7 7\n" + LUT3D.identity(size: 2).cubeText(title: "paper"))
        let split = SplitOpticalPrint(dyeToLogExposure: dyeToPaper, logExposureToPrint: paper)
        let variant = PrintMediumVariant(
            id: "optical", displayName: "optical", medium: .reflection, print: .identity(), exposurePerUnit: .one,
            enlargerGlare: 0.003)
        let base = try stock("kodak-portra-400")
        let s = Stock(
            id: "split", displayName: "split", status: "fixture", boxSpeed: 400, densityRange: 1,
            negative: base.negative, print: .identity(),
            manifestSchema: 3, emulationRevision: "test", negativeCoordinateSpace: .layerLog,
            exposureTransform: base.exposureTransform, printVariants: [variant])
        let r = try FilmRenderer(gpu: gpu, stock: s, splitPrints: ["optical": split])
        var settings = DevelopSettings()
        settings.printMediumID = "optical"
        settings.spatialOptics = true
        let f = try frame(gpu, 32, 8) { _, _ in SIMD3(repeating: 0.125) }
        let original = try read(r.render(f, settings: settings).image.texture)[0]
        settings.printExposure = 2
        let shifted = try read(r.render(f, settings: settings).image.texture)[0]
        #expect(simd_abs(original - shifted - SIMD3(repeating: 2 * log10(2) / 4)).max() < 0.001)
        #expect(simd_abs(split.compensationStops(boxDye: .zero, shiftedDye: .one) + 1 / log10(Float(2))).max() < 1e-5)
    }

    @Test(.enabled(if: Self.hasBakedSchema3Stocks)) func croppedFilmPlaneMatchesWholePrintedFrame() throws {
        let gpu = try GPU()
        let r = try FilmRenderer(gpu: gpu, stock: stock("kodak-portra-400"))
        let settings = DevelopSettings(grain: 1, grainSeed: 1957)
        let full = try frame(gpu, 520, 96) { _, _ in SIMD3(repeating: 0.18) }
        let crop = try frame(gpu, 141, 32) { _, _ in SIMD3(repeating: 0.18) }
        let whole = try read(r.render(full, settings: settings).image.texture)
        let roi = try FilmGrainWindow(x: 219, y: 19, width: 141, height: 32, fullLongSide: 520)
        let part = try read(r.render(crop, settings: settings, grainWindow: roi).image.texture)
        #expect(part.indices.allSatisfy { part[$0] == whole[(19 + $0 / 141) * 520 + 219 + $0 % 141] })
        let thumbnail = try frame(gpu, 1, 1, scale: 1 / 520) { _, _ in SIMD3(repeating: 0.18) }
        let fullWindow = try FilmGrainWindow(x: 0, y: 0, width: 520, height: 96, fullLongSide: 520)
        let integrated = try read(r.render(thumbnail, settings: settings, grainWindow: fullWindow).image.texture)[0]
        let reference = whole.reduce(SIMD3<Double>.zero) { $0 + SIMD3<Double>($1) } / Double(whole.count)
        #expect(simd_abs(integrated - SIMD3<Float>(reference)).max() < 0.0006)
    }

    @Test(.enabled(if: Self.hasBakedSchema3Stocks)) func captureDetailIsContinuousAsGrainTurnsOn() throws {
        let gpu = try GPU(), renderer = try FilmRenderer(gpu: gpu, stock: stock("kodak-portra-400"))
        let edge = try frame(gpu, 61, 17) { x, _ in SIMD3(repeating: x < 30 ? 0.06 : 0.48) }
        var settings = DevelopSettings(sharpen: true)
        let clean = try read(renderer.render(edge, settings: settings).image.texture)
        settings.grain = 1e-8
        let cloud = try read(renderer.render(edge, settings: settings).image.texture)
        #expect(zip(clean, cloud).allSatisfy { simd_abs($0-$1).max() <= 0.0005 })
        settings.sharpen = false
        let soft = try read(renderer.render(edge, settings: settings).image.texture)
        #expect(zip(soft, cloud).contains { simd_abs($0-$1).max() > 0.01 })
    }

    @Test(.enabled(if: Self.hasBakedSchema3Stocks)) func twoBandBrickStaysWithinNativeMemoryBudget() throws {
        let gpu = try GPU()
        let stock = try stock("kodak-portra-400")
        let region = try FilmGrainWindow(x: 4311, y: 2034, width: 512, height: 512, fullLongSide: 9504)
        let flat = try frame(gpu, 512, 512) { _, _ in SIMD3(repeating: 0.4) }
        let target = try gpu.makeTexture(width: 512, height: 512)
        let cb = try #require(gpu.queue.makeCommandBuffer())
        let bytes = try DyeCloudPrint.encode(
            gpu: gpu, frame: flat, stock: stock, settings: .init(grain: 1),
            densities: flat.texture, output: target, lut: stock.print.makeTexture(device: gpu.device),
            params: PrintParams(offset: .zero, lutSize: stock.print.size), tone: nil,
            presence: .bypass, window: region, into: cb)
        try complete(cb)
        print("Two-band grain native scratch bytes=\(bytes) at 9504 px / 36 mm")
        #expect(bytes > 0 && bytes <= Int(1.27 * 1_048_576))
    }

    @Test func actualPaperTexturesAndScalarAcetateRender() throws {
        let gpu = try GPU()
        let s = MonochromeFilm.triX.stock(acetateHalation: true)
        let r = try FilmRenderer(gpu: gpu, stock: s)
        let f = try frame(gpu, 63, 7) { x, _ in SIMD3(repeating: x < 30 ? 0.125 : 2) }
        for paper in BWPaper.allCases {
            let t = try paper.texture(gpu.device)
            #expect(t.width == 1024 && t.height == 7 && t.pixelFormat == .r32Float)
            for grade in PaperGrade.allCases {
                var settings = DevelopSettings(paperGrade: grade)
                settings.printMediumID = paper.rawValue
                let predicted = try PrintPatchResponse(stock: s, settings: settings).sample(
                    SIMD3(repeating: 0.125), baseStops: 0
                ).rgb
                let on = try read(r.render(f, settings: settings).image.texture)
                #expect(simd_abs(on[0] - predicted).max() < 0.001)
                settings.halation = true
                let halo = try read(r.render(f, settings: settings).image.texture)
                #expect(halo.allSatisfy { $0.x == $0.y && $0.y == $0.z })
            }
        }
    }

    @Test func dualIlluminantUsesPCSWhiteAndClampedMireds() throws {
        typealias C = DNGColorCalibration
        let fm = simd_double3x3(diagonal: C.pcs)
        let first = C.Profile(
            kelvin: 2856, colorMatrix: simd_double3x3(diagonal: SIMD3(0.7, 1, 1.2)), forwardMatrix: fm)
        let cc = simd_double3x3(rows: [SIMD3(1, 0.1, 0), SIMD3(0, 0.9, 0.1), SIMD3(0.05, 0, 1)])
        let second = C.Profile(
            kelvin: 6504, colorMatrix: matrix_identity_double3x3, cameraCalibration: cc, forwardMatrix: fm)
        let model = try C(first: first, second: second, analogBalance: SIMD3(1.1, 0.9, 1.25))
        #expect(simd_distance(model.rawToRec2020 * model.cameraNeutral, .one) < 1e-5)
        let neutralFloat = SIMD3<Float>(Float(model.cameraNeutral.x), Float(model.cameraNeutral.y), Float(model.cameraNeutral.z))
        #expect(simd_distance(model.apply(rawRGB: neutralFloat), .one) < 1e-5)
        #expect(simd_distance(model.rawToRec2020Float * neutralFloat, .one) < 1e-5)
        #expect(AppleRawDecoder.dngCalibration(for: URL(fileURLWithPath: "/nonexistent.dng")) == nil)
        #expect(abs(model.secondWeight - (1 / 5503.0 - 1 / 2856.0) / (1 / 6504.0 - 1 / 2856.0)) < 1e-12)
        let wrong = C.xyzToRec2020 * C.bradford(from: C.d55, to: C.d65) * C.pcs
        #expect(simd_distance(wrong, .one) > 0.05)
        #expect(
            try C(first: first, second: .init(kelvin: 4500, colorMatrix: matrix_identity_double3x3)).secondWeight == 1)
    }

    @Test func reviewHardeningPaperGradesSilverTablesHalationBoundsAndGlareFallback() throws {
        // Every PaperGrade including grade 00 (-1) maps safely to a unique non-empty title.
        let titles = PaperGrade.allCases.map(\.title)
        #expect(titles.count == 7 && Set(titles).count == 7 && titles.allSatisfy { !$0.isEmpty })
        #expect(PaperGrade.doubleZero.title.hasPrefix("00"))

        // ManualToneTables follows BWPaper.light for silver paper variants instead of the fallback print LUT.
        let triX = MonochromeFilm.triX.stock()
        var gradeSettings = DevelopSettings(paperGrade: .extraHard)
        gradeSettings.printMediumID = BWPaper.fbClassic.rawValue
        let hard = ManualToneTables(adjustments: try ManualAdjustments(contrast: 50), referenceStops: 0,
                                    stock: triX, settings: gradeSettings)
        gradeSettings.paperGrade = .doubleZero
        let soft = ManualToneTables(adjustments: try ManualAdjustments(contrast: 50), referenceStops: 0,
                                    stock: triX, settings: gradeSettings)
        #expect(hard.transfer != soft.transfer)

        let gpu = try GPU()
        let field = try HalationField(gpu: gpu)

        // Full-res 6000x4000 Portra 400 (180 um) and 6000x4000 / 1024x1024 CineStill 800T (270 um) stay within bounds.
        let portraHalo = Stock.Halation(strength: 0.015, greenShare: 0.25, radiusMicrometres: 180, thresholdStops: 2.5)
        let cineHalo = Stock.Halation(strength: 0.14, greenShare: 0.06, radiusMicrometres: 270, thresholdStops: 2.5)
        for (w, h, halo) in [(6000, 4000, portraHalo), (6000, 4000, cineHalo), (1024, 1024, cineHalo)] {
            let fullTex = try gpu.makeTexture(width: w, height: h)
            let fullCB = try #require(gpu.queue.makeCommandBuffer())
            let ret = try field.returnedExposure(from: fullTex, scale: 1, gate: 36_000, halation: halo, into: fullCB)
            try complete(fullCB)
            #expect(ret.allocatedBytes > 0)
        }

        // Tiny positive radius clamps safely before Int conversion without trapping.
        let tinyHalo = Stock.Halation(strength: 0.015, greenShare: 0.25, radiusMicrometres: 1e-30, thresholdStops: 2.5)
        let tinyTex = try gpu.makeTexture(width: 128, height: 128)
        let tinyCB = try #require(gpu.queue.makeCommandBuffer())
        let tinyRet = try field.returnedExposure(from: tinyTex, scale: 1, gate: 36_000, halation: tinyHalo, into: tinyCB)
        try complete(tinyCB)
        #expect(tinyRet.allocatedBytes > 0)

        // HalationField rejects adversarial huge radii before allocating stencils.
        let f = try frame(gpu, 128, 128) { _, _ in SIMD3(repeating: 1.0) }
        let huge = Stock.Halation(strength: 0.2, greenShare: 0.3, radiusMicrometres: 50_000, thresholdStops: 2)
        let cb = try #require(gpu.queue.makeCommandBuffer())
        #expect(throws: StockError.self) {
            _ = try field.returnedExposure(from: f.texture, scale: 1, gate: 36_000, halation: huge, into: cb)
        }

        // A print variant declaring enlargerGlare without split tables falls back cleanly instead of throwing.
        let variant = PrintMediumVariant(
            id: "optical", displayName: "Optical", medium: .reflection, print: .identity(size: 2),
            exposurePerUnit: .one, enlargerGlare: 0.003)
        let glareStock = Stock(
            id: "glare-fallback", displayName: "Glare", status: "fixture", boxSpeed: 400, densityRange: 1,
            negative: .identity(size: 2), print: .identity(size: 2),
            manifestSchema: 3, emulationRevision: "test", printVariants: [variant])
        let renderer = try FilmRenderer(gpu: gpu, stock: glareStock)
        var settings = DevelopSettings()
        settings.printMediumID = "optical"
        settings.spatialOptics = true
        let rendered = try renderer.render(f, settings: settings)
        #expect(rendered.image.width == 128 && rendered.image.height == 128)
    }
}

import Foundation
import Metal
import simd
import Testing
@testable import ArgentCore
@testable import ArgentRoll

@Suite(.serialized, .syntheticRaws) struct BracketMergeMeasureTests {
    static var enabled: Bool { ProcessInfo.processInfo.environment["ARGENT_MEASURE"] != nil }

    static func folder(_ name: String) -> URL {
        let url = SyntheticRaw.folder.appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func options(longSide: Int?) -> DecodeOptions {
        var options = DecodeOptions()
        options.maxLongSide = longSide
        options.lensCorrection = false
        if longSide == nil { options.tileSize = RollDeveloper.decodeTile; options.learnedTileSize = RollDeveloper.learnedDecodeTile }
        return options
    }

    static func rgb(_ pixels: [Float16], _ i: Int) -> SIMD3<Float> {
        SIMD3(Float(pixels[4 * i]), Float(pixels[4 * i + 1]), Float(pixels[4 * i + 2]))
    }

    static func deviation(_ values: [Float]) -> Float {
        guard !values.isEmpty else { return .nan }
        let sorted = values.sorted(), median = sorted[sorted.count / 2]
        let spread = values.map { abs($0 - median) }.sorted()
        return 1.4826 * spread[spread.count / 2]
    }

    @Test(.enabled(if: enabled))
    func bracketsOpen() throws {
        let gpu = try GPU()
        let decoders: [(String, RawDecoder)] = [
            ("default", ChosenDecoder(gpu: gpu, choices: DecoderChoices(route: .raw9))),
            ("in-house", try InHouseDecoder(gpu: gpu)),
        ]
        var options = DecodeOptions()
        options.maxLongSide = 384
        options.lensCorrection = false
        for count in [3, 5, 9] {
            for span in [1.0, 2.0, 3.0] {
                let members = BracketSynth.evenly(count: count, span: span)
                let urls = try BracketSynth.write(from: SyntheticRaw.base, into: Self.folder("g0"), members: members,
                                                  noise: .modelled(seed: 3), firstNumber: 501)
                defer { for url in urls { try? FileManager.default.removeItem(at: url) } }
                let step = 2 * span / Double(count - 1)
                for (name, decoder) in decoders {
                    let pixels = try urls.map { ExposureAnalyzer.pixels(of: try decoder.decode($0, options: options).texture) }
                    #expect(Set(pixels.map(\.count)).count == 1, "\(name) \(count) at ±\(span)")
                    var worst = 0.0
                    for k in 1..<count {
                        var logs: [Double] = []
                        for i in 0..<(pixels[0].count / 4) {
                            let a = Double(simd_dot(Self.rgb(pixels[k - 1], i), Rec2020.luma))
                            let b = Double(simd_dot(Self.rgb(pixels[k], i), Rec2020.luma))
                            if a > 0.02, b < 0.6 { logs.append(log2(b / a)) }
                        }
                        let median = logs.sorted()[logs.count / 2]
                        worst = max(worst, abs(median - step))
                        #expect(abs(median - step) < 0.05, "\(name) \(count) at ±\(span), step \(k): \(median) over \(logs.count) pixels")
                    }
                    print(String(format: "G0 %@  %d frames at ±%.0f: every one opens, steps of %.2f stop within %.3f", name, count, span, step, worst))
                }
            }
        }
    }

    @Test(.enabled(if: enabled))
    func worthIt() throws {
        let gpu = try GPU()
        let decoder = ChosenDecoder(gpu: gpu, choices: DecoderChoices(route: .raw9))
        let merger = try BracketMerge(gpu: gpu)
        let sizes = (ProcessInfo.processInfo.environment["ARGENT_SIZES"] ?? "full,2048").split(separator: ",")
        func bracket(_ centre: Double, seed: UInt64, _ name: String) throws -> [URL] {
            let synth = [-2.0, 0, 2].enumerated().map { BracketSynth.Member(stops: centre + $1, secondsAfterFirst: 0.3 * Double($0)) }
            return try BracketSynth.write(from: SyntheticRaw.base, into: Self.folder(name), members: synth,
                                          noise: .modelled(seed: seed), firstNumber: 301)
        }
        let shadows = try [UInt64(21), 22].map { try bracket(-3, seed: $0, "worth-shadows-\($0)") }
        let highlights = try bracket(1, seed: 21, "worth-highlights")
        defer { for url in shadows.flatMap({ $0 }) + highlights { try? FileManager.default.removeItem(at: url) } }
        let info = try ARWFrameInfo.read(from: highlights[1])
        let iso = Double(info.iso ?? 100)
        let layout = try ARWLayout.read(from: highlights[1])
        let clip = try #require(BodyProfile.a7IV.clip(for: layout, iso: iso))
        let stops: [Double] = [-2, 0, 2]
        let members = stops.map { BracketMerge.Member(stops: $0, iso: iso, clip: clip) }
        let terms = stops.map { merger.noiseTerms(members[0], stops: $0) }
        func lumaVariance(_ rgb: SIMD3<Float>, _ t: BracketMerge.NoiseTerms) -> Float {
            let dn = simd_max(BracketMerge.clipBasis * rgb, .zero) / t.units
            return t.units * t.units * simd_dot(BracketMerge.noiseLuma * BracketMerge.noiseLuma, t.shot * dn + SIMD3(repeating: t.read))
        }
        func merged(_ urls: [URL], _ longSide: Int?) throws -> BracketMerge.Result {
            try merger.merge(base: 1, members: members, wantsMoved: false) { i in
                try decoder.decode(urls[i], options: Self.options(longSide: longSide))
            }
        }

        for size in sizes {
            let longSide = size == "full" ? nil : Int(size)

            do {
                var darks: [[Float16]] = [], bases: [[Float16]] = [], brights: [[Float16]] = [], merges: [[Float16]] = []
                for urls in shadows {
                    darks.append(ExposureAnalyzer.pixels(of: try decoder.decode(urls[0], options: Self.options(longSide: longSide)).texture))
                    bases.append(ExposureAnalyzer.pixels(of: try decoder.decode(urls[1], options: Self.options(longSide: longSide)).texture))
                    brights.append(ExposureAnalyzer.pixels(of: try decoder.decode(urls[2], options: Self.options(longSide: longSide)).texture))
                    merges.append(ExposureAnalyzer.pixels(of: try merged(urls, longSide).frame.texture))
                }
                let low = 0.18 * Float(exp2(-6.0)), high = 0.18 * Float(exp2(-4.0)), gain = Float(exp2(-2.0))
                var darkDifferences: [Float] = [], baseDifferences: [Float] = [], brightDifferences: [Float] = [], mergeDifferences: [Float] = []
                var predictedBase: Double = 0, predictedBright: Double = 0, predictedMerge: Double = 0
                for i in 0..<(bases[0].count / 4) {
                    let mean = (Self.rgb(merges[0], i) + Self.rgb(merges[1], i)) / 2
                    let y = simd_dot(mean, Rec2020.luma)
                    guard y >= low, y < high else { continue }
                    darkDifferences.append(4 * simd_dot(Self.rgb(darks[0], i) - Self.rgb(darks[1], i), Rec2020.luma))
                    baseDifferences.append(simd_dot(Self.rgb(bases[0], i) - Self.rgb(bases[1], i), Rec2020.luma))
                    brightDifferences.append(gain * simd_dot(Self.rgb(brights[0], i) - Self.rgb(brights[1], i), Rec2020.luma))
                    mergeDifferences.append(simd_dot(Self.rgb(merges[0], i) - Self.rgb(merges[1], i), Rec2020.luma))
                    let variances = terms.map { lumaVariance(mean, $0) }
                    predictedBase += Double(variances[1])
                    predictedBright += Double(variances[2])
                    predictedMerge += 1 / Double(variances.reduce(0) { $0 + 1 / $1 })
                }
                let dark = Self.deviation(darkDifferences), base = Self.deviation(baseDifferences)
                let bright = Self.deviation(brightDifferences), merge = Self.deviation(mergeDifferences)
                let measuredFall = Double(log2(base / merge)), predictedFall = 0.5 * log2(predictedBase / predictedMerge)
                let best = 1 / (1 / (dark * dark) + 1 / (base * base) + 1 / (bright * bright)).squareRoot()
                print(String(format: "G4 %@, ISO %.0f, %d shadow pixels 5 stops under mid-gray: noise falls %.3f stops, the ratio predicts %.3f (%.2f of it)",
                             String(size), iso, baseDifferences.count, measuredFall, predictedFall, measuredFall / predictedFall))
                print(String(format: "     noise after gain: the darkest member %.6f, the base %.6f, the brighter %.6f (%.3f stops under the base; the model says %.3f), the merge %.6f, the best weighing of the three %.6f",
                             dark / Float(2).squareRoot(), base / Float(2).squareRoot(), bright / Float(2).squareRoot(), log2(base / bright),
                             0.5 * log2(predictedBase / predictedBright), merge / Float(2).squareRoot(), best / Float(2).squareRoot()))
                #expect(baseDifferences.count > 10_000, "\(size): \(baseDifferences.count) pixels")
                #expect(measuredFall >= 0.7 * predictedFall, "\(size): \(measuredFall) against \(predictedFall)")
            }

            let result = try merged(highlights, longSide)
            let ceiling = result.ceilingStops
            let merge = ExposureAnalyzer.pixels(of: result.frame.texture)
            let base = ExposureAnalyzer.pixels(of: try decoder.decode(highlights[1], options: Self.options(longSide: longSide)).texture)
            let dark = ExposureAnalyzer.pixels(of: try decoder.decode(highlights[0], options: Self.options(longSide: longSide)).texture)
            let gain = Float(exp2(2.0))
            let sampleClip = clip * 2
            var light: [Float] = [], red: [Float] = [], blue: [Float] = []
            var byLight: [Int: (Int, Float, Float)] = [:]
            for i in 0..<(base.count / 4) {
                let b = Self.rgb(base, i), d = Self.rgb(dark, i) * gain, m = Self.rgb(merge, i)
                guard BracketMerge.clipLevel(b) >= clip, BracketMerge.clipLevel(d) < 0.8 * sampleClip else { continue }
                let yd = simd_dot(d, Rec2020.luma), ym = simd_dot(m, Rec2020.luma)
                guard yd > 0, ym > 0, log2(yd / 0.18) < 5, d.min() > 1e-3, m.min() > 1e-3 else { continue }
                let l = log2(ym / yd), r = log2(m.x / m.y) - log2(d.x / d.y), u = log2(m.z / m.y) - log2(d.z / d.y)
                light.append(l); red.append(r); blue.append(u)
                let band = Int(floor(log2(yd / 0.18) * 2))
                let previous = byLight[band] ?? (0, 0, 0)
                byLight[band] = (previous.0 + 1, max(previous.1, abs(l)), max(previous.2, max(abs(r), abs(u))))
            }
            func quantile(_ values: [Float], _ q: Double) -> Float {
                let sorted = values.sorted()
                return sorted.isEmpty ? .nan : sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))]
            }
            print(String(format: "G4 %@, %d pixels the base clips under +5 stops: merged against the darkest, light median %+.4f (99%% of |d| %.4f), red/green %+.4f (%.4f), blue/green %+.4f (%.4f); the merge holds light to %+.2f stops",
                         String(size), light.count, quantile(light, 0.5), quantile(light.map(abs), 0.99), quantile(red, 0.5),
                         quantile(red.map(abs), 0.99), quantile(blue, 0.5), quantile(blue.map(abs), 0.99), ceiling))
            for band in byLight.keys.sorted() {
                let v = byLight[band]!
                print(String(format: "     %+.1f to %+.1f stops over mid-gray: %8d pixels, largest |light| %.4f, largest |hue| %.4f",
                             Double(band) / 2, Double(band + 1) / 2, v.0, v.1, v.2))
            }
            #expect(light.count > 1000, "\(size): \(light.count) pixels")
            for (name, values) in [("light", light), ("red", red), ("blue", blue)] {
                #expect(abs(quantile(values, 0.5)) <= 0.01 && quantile(values.map(abs), 0.99) <= 0.03, "\(size) \(name)")
            }
        }
    }
}

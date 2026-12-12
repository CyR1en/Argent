import Foundation

/// The Negative pass uses a half-float local base for the burn's colour and writes it to alpha for the Print pass.
/// Read the same two table entries with that same fraction for both, once per patch across all print levels.
private struct PatchTonePosition {
    let low: Int
    let fraction: Float

    @inline(__always)
    init(_ baseStops: Float) {
        let base = Float(Float16(baseStops))
        let last = PrintToneTableInfo.entries - 1
        let t = min(max((base - PrintToneTableInfo.firstStops) / PrintToneTableInfo.stepStops, 0), Float(last))
        low = min(Int(t), last - 1)
        fraction = t - Float(low)
    }

    @inline(__always)
    func adjustment(_ table: [SIMD4<Float>], rowStart: Int = 0) -> SIMD4<Float> {
        let index = rowStart &+ low
        let a = table[index]
        return a + fraction * (table[index &+ 1] - a)
    }
}

/// A single grade of `BWPaper.light`. Resolve the paper's aim and table once instead of looking up both
/// dictionaries again for every patch and print level.
private struct PatchSilverPaper: Sendable {
    let aim: Float
    let range: Float
    let start: Int
    let densities: [Float]

    init(_ paper: BWPaper, range: Float, grade: PaperGrade) {
        densities = paper.densities
        aim = paper.aim
        self.range = range
        start = (grade.rawValue + 1) * 1024
    }

    @inline(__always)
    func light(_ amount: Float) -> Float {
        let h = aim - (amount - 0.5) * range
        let t = min(1023, max(0, (h + 1.5) * (1023 / 4)))
        let i = min(1022, Int(t))
        // The silver density texture is r32Float, but print_amounts reads it
        // through texture3d<half>. Round both nodes before interpolation.
        let a = Float(Float16(densities[start + i]))
        let b = Float(Float16(densities[start + i + 1]))
        let light = pow(10, -(a + (t - Float(i)) * (b - a)))
        return Float(Float16(light))
    }
}

/// The parts of a patch's exposure and paper response shared by every print level. The LUTs are borrowed only
/// while sampling, so evaluating a patch needs no retain of their storage.
private struct PatchTransform: Sendable {
    let layerExposure: LayerExposureFast?
    let encoding: LogEncoding
    let monochromeWeights: SIMD3<Float>?
    let logFloor: Float
    let gradeContrast: Float
    let ratingStops: Float
    let layerGain: Float
    let toneGray: SIMD3<Float>?

    init(stock: Stock, settings: DevelopSettings) {
        layerExposure = stock.negativeCoordinateSpace == .layerLog
            ? LayerExposureFast(stock: stock, illuminantID: settings.captureIlluminantID) : nil
        encoding = stock.negative.encoding
        monochromeWeights = stock.monochrome?.weights(for: settings.monochromeFilter)
        logFloor = layerExposure == nil ? min(1e-6, encoding.decode(0)) : 0
        gradeContrast = settings.paperGrade.contrast
        ratingStops = settings.exposureStops(boxSpeed: stock.boxSpeed)
        layerGain = layerExposure == nil ? 1 : exp2(ratingStops)
        toneGray = settings.tone.isActive ? settings.tone.stockGray(stock: stock, settings: settings) : nil
    }

    /// As in Metal's encode_log, a scene-log stock applies its rating after the log floor.
    @inline(__always)
    func encode(_ linear: Float) -> Float {
        let stops = log2(max(linear, logFloor) / encoding.midGray) + ratingStops
        return min(max((stops + encoding.stopsBelowMidGray) / encoding.range, 0), 1)
    }

    @inline(__always)
    func dye(_ scene: SIMD3<Float>, _ negative: LUT3D.Sampler) -> SIMD3<Float> {
        let compressed = GamutCompression.compress(scene)
        if let layerExposure {
            return negative.storedSample(layerExposure.address(exposed: compressed * layerGain))
        } else if let monochromeWeights {
            return negative.storedMonochrome(encode((compressed * monochromeWeights).sum()), diagonal: true)
        } else {
            return negative.storedSample(SIMD3(encode(compressed.x), encode(compressed.y), encode(compressed.z)))
        }
    }

    @inline(__always)
    func printed(_ sumDye: SIMD3<Float>, _ print: LUT3D.Sampler) -> (rgb: SIMD3<Float>, clamped: Bool) {
        if monochromeWeights != nil {
            let density = 0.5 + (sumDye.x - 0.5) * gradeContrast
            return (print.storedMonochrome(density, diagonal: false), density < 0 || density > 1)
        }
        // The sampler already clamps to its domain. Only a non-unit domain needs the print's separate saturation.
        let address = print.isUnitDomain ? sumDye : LUT3D.clamp(sumDye, .zero, .one)
        let rgb = print.storedSample(address)
        return (rgb, sumDye.min() < 0 || sumDye.max() > 1)
    }
}

/// A small CPU prediction of a stock print before grain, sharpening, halation and output conversion.
/// The caller supplies the patch's approximate local tone base; the renderer uses a guided field.
package struct PrintPatchResponse: Sendable {
    private let negative: LUT3D
    private let print: LUT3D
    private let transform: PatchTransform
    private let silverPaper: PatchSilverPaper?
    private let offset: SIMD3<Float>
    private let tone: [SIMD4<Float>]

    package init(stock: Stock, settings: DevelopSettings) throws {
        let resolved = (try? stock.resolved(processID: settings.processID, printMediumID: settings.printMediumID)) ?? stock
        try self.init(resolvedStock: resolved, settings: settings, precomputedNegatives: nil)
    }

    package init(resolvedStock stock: Stock, settings: DevelopSettings, precomputedNegatives: [SIMD3<Float>]? = nil) throws {
        negative = stock.negative
        print = stock.print
        transform = PatchTransform(stock: stock, settings: settings)
        silverPaper = stock.silverPaper.map { PatchSilverPaper($0, range: stock.densityRange, grade: settings.paperGrade) }
        offset = settings.printOffset(for: stock)
        tone = settings.tone.isActive
            ? try settings.tone.table(resolvedStock: stock, settings: settings, precomputedNegatives: precomputedNegatives)
            : []
        precondition(tone.isEmpty || tone.count == PrintToneTableInfo.entries)
    }

    @inline(__always)
    package func sample(_ rgb: SIMD3<Float>, baseStops: Float) -> (rgb: SIMD3<Float>, clamped: Bool) {
        if tone.isEmpty {
            let amounts = negative.withSampler { transform.dye(rgb, $0) } + offset
            if let silverPaper { return (SIMD3(repeating: silverPaper.light(amounts.x)), false) }
            return print.withSampler { transform.printed(amounts, $0) }
        }
        return withFastSample { sample in sample(rgb, baseStops) }
    }

    /// Zero-ARC batch sampler over the same response (used by `AutoDetail` and sequence predictors).
    package func withFastSample<R>(_ body: ((SIMD3<Float>, Float) -> (rgb: SIMD3<Float>, clamped: Bool)) -> R) -> R {
        negative.withSampler { negSampler in
            @inline(__always)
            func amounts(_ rgb: SIMD3<Float>, _ baseStops: Float) -> SIMD3<Float> {
                var scene = rgb
                var adjustment = SIMD4<Float>.zero
                if !tone.isEmpty {
                    adjustment = PatchTonePosition(baseStops).adjustment(tone)
                    if adjustment.w != 0 {
                        scene = PrintTone.takingColour(from: rgb, share: adjustment.w, gray: adjustment.w > 0 ? transform.toneGray : nil)
                    }
                }
                let dye = transform.dye(scene, negSampler)
                return dye + offset + SIMD3(adjustment.x, adjustment.y, adjustment.z)
            }
            if let silverPaper {
                return body { rgb, base in (SIMD3(repeating: silverPaper.light(amounts(rgb, base).x)), false) }
            }
            return print.withSampler { printSampler in
                body { rgb, base in transform.printed(amounts(rgb, base), printSampler) }
            }
        }
    }
}

/// Multi-level batch evaluator for sequence response curves. Shares stock LUTs, exposure
/// transforms, and negative dye evaluations across all candidate print levels of one frame
/// with zero per-sample ARC overhead.
package struct PrintPatchBatch: Sendable {
    private let negative: LUT3D
    private let print: LUT3D
    private let transform: PatchTransform
    private let silverPaper: PatchSilverPaper?
    private let hasTone: Bool
    private let hasBurn: Bool
    private let offsets: [SIMD3<Float>]
    private let toneTables: [SIMD4<Float>]
    package let levelCount: Int

    package init(resolvedStock resolved: Stock, baseSettings: DevelopSettings, burn: Float,
                 offsets: [SIMD3<Float>], toneTables: [SIMD4<Float>]) {
        negative = resolved.negative
        print = resolved.print
        transform = PatchTransform(stock: resolved, settings: baseSettings)
        silverPaper = resolved.silverPaper.map { PatchSilverPaper($0, range: resolved.densityRange, grade: baseSettings.paperGrade) }
        hasTone = baseSettings.tone.isActive
        hasBurn = burn != 0 && resolved.monochrome == nil
        self.offsets = offsets
        self.toneTables = toneTables
        levelCount = offsets.count
    }

    package static var toneTableEntries: Int { PrintToneTableInfo.entries }

    package func evaluate(samples: [SIMD3<Float>], weights: [Float], bases: [Float]) -> (sumL: [Float], sumC: [Float]) {
        let levels = levelCount
        var sumC = [Float](repeating: 0, count: levels)
        guard levels > 0, !samples.isEmpty else { return (sumC, sumC) }

        let entries = PrintToneTableInfo.entries
        precondition(weights.count >= samples.count, "a weight for every sample")
        if hasTone {
            precondition(bases.count >= samples.count, "a tone base for every sample")
            precondition(toneTables.count >= levels * entries, "a tone table for every level")
        }
        // Keep each patch's L* in Float, then round the weighted sum back to Float once to reduce sensitivity
        // to patch order. Clipped weights add in the same precision and order as the caller's total.
        var sumL = [Double](repeating: 0, count: levels)
        let transform = self.transform
        let toneGray = transform.toneGray
        let silverPaper = self.silverPaper

        negative.withSampler { negSampler in
            print.withSampler { printSampler in
                sumL.withUnsafeMutableBufferPointer { lOut in
                    sumC.withUnsafeMutableBufferPointer { cOut in
                        @inline(__always)
                        func accumulate(_ sumDye: SIMD3<Float>, weight: Float, level: Int) {
                            let rgb: SIMD3<Float>
                            let clamped: Bool
                            if let silverPaper {
                                rgb = SIMD3(repeating: silverPaper.light(sumDye.x))
                                clamped = false
                            } else {
                                (rgb, clamped) = transform.printed(sumDye, printSampler)
                            }
                            let y = min(max((rgb * Rec2020.luma).sum(), 0), 1)
                            let lightness = y > 0.008856 ? 116 * cbrt(y) - 16 : 903.3 * y
                            lOut[level] += Double(weight) * Double(lightness)
                            if clamped { cOut[level] += weight }
                        }

                        guard hasTone else {
                            for i in samples.indices {
                                let dye = transform.dye(samples[i], negSampler)
                                let w = weights[i]
                                for level in offsets.indices {
                                    accumulate(dye + offsets[level], weight: w, level: level)
                                }
                            }
                            return
                        }

                        for i in samples.indices {
                            let rgb = samples[i]
                            let w = weights[i]
                            let position = PatchTonePosition(bases[i])
                            var desatFactor: Float = 0
                            var grayDelta = SIMD3<Float>.zero
                            // As `PrintTone.takingColour`: measure pale against the stock's own gray
                            // and take colour toward that gray at the scene's luminance.
                            if hasBurn {
                                let balanced = toneGray.map { rgb / $0 } ?? rgb
                                let y = (balanced * Rec2020.luma).sum()
                                let spread = (balanced.max() - balanced.min()) / max(y, 1e-4)
                                let sx = min(max((spread - 0.5) * 2, 0), 1)
                                desatFactor = 1 - sx * sx * (3 - 2 * sx)
                                if let toneGray {
                                    grayDelta = toneGray * (rgb * Rec2020.luma).sum() - rgb
                                } else {
                                    grayDelta = SIMD3<Float>(repeating: y) - rgb
                                }
                            }
                            var rowStart = 0
                            if desatFactor == 0 || grayDelta == .zero {
                                let dye = transform.dye(rgb, negSampler)
                                for level in offsets.indices {
                                    let adj = position.adjustment(toneTables, rowStart: rowStart)
                                    accumulate(dye + offsets[level] + SIMD3(adj.x, adj.y, adj.z), weight: w, level: level)
                                    rowStart &+= entries
                                }
                            } else {
                                // Different burn shares can round to exactly the same scene, especially
                                // on a neutral ramp. Reuse the dye only for an exact match.
                                var lastScene = SIMD3<Float>(repeating: .nan)
                                var dye = SIMD3<Float>.zero
                                for level in offsets.indices {
                                    let adj = position.adjustment(toneTables, rowStart: rowStart)
                                    let scene = adj.w == 0 ? rgb : rgb + (adj.w * desatFactor) * grayDelta
                                    if scene != lastScene {
                                        dye = transform.dye(scene, negSampler)
                                        lastScene = scene
                                    }
                                    accumulate(dye + offsets[level] + SIMD3(adj.x, adj.y, adj.z), weight: w, level: level)
                                    rowStart &+= entries
                                }
                            }
                        }
                    }
                }
            }
        }
        return (sumL.map(Float.init), sumC)
    }
}

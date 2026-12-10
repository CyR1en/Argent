import Foundation

/// A small CPU prediction of a stock print before grain, sharpening, halation and output conversion.
/// The caller supplies the patch's approximate local tone base; the renderer uses a guided field.
package struct PrintPatchResponse: Sendable {
    private let negative: LUT3D
    private let print: LUT3D
    private let isLayerLog: Bool
    private let layerExposure: LayerExposureFast?
    private let encoding: LogEncoding
    private let isMonochrome: Bool
    private let monochromeWeights: SIMD3<Float>?
    private let silverPaper: BWPaper?
    private let densityRange: Float
    private let grade: PaperGrade
    private let gradeContrast: Float
    private let gain: Float
    private let offset: SIMD3<Float>
    private let tone: [SIMD4<Float>]
    /// The gray a burn takes colour toward where it is not the scene's (`PrintTone.stockGray`).
    private let toneGray: SIMD3<Float>?

    package init(stock: Stock, settings: DevelopSettings) throws {
        let resolved = (try? stock.resolved(processID: settings.processID, printMediumID: settings.printMediumID)) ?? stock
        try self.init(resolvedStock: resolved, settings: settings, precomputedNegatives: nil)
    }

    package init(resolvedStock stock: Stock, settings: DevelopSettings, precomputedNegatives: [SIMD3<Float>]? = nil) throws {
        negative = stock.negative
        print = stock.print
        isLayerLog = stock.negativeCoordinateSpace == .layerLog
        layerExposure = isLayerLog ? LayerExposureFast(stock: stock, illuminantID: settings.captureIlluminantID) : nil
        encoding = stock.negative.encoding
        isMonochrome = stock.monochrome != nil
        monochromeWeights = stock.monochrome?.weights(for: settings.monochromeFilter)
        silverPaper = stock.silverPaper
        densityRange = stock.densityRange
        grade = settings.paperGrade
        gradeContrast = settings.paperGrade.contrast
        gain = exp2(settings.exposureStops(boxSpeed: stock.boxSpeed))
        offset = settings.printOffset(for: stock)
        tone = settings.tone.isActive
            ? try settings.tone.table(resolvedStock: stock, settings: settings, precomputedNegatives: precomputedNegatives)
            : []
        toneGray = settings.tone.isActive ? settings.tone.stockGray(stock: stock, settings: settings) : nil
    }

    @inline(__always)
    package func sample(_ rgb: SIMD3<Float>, baseStops: Float) -> (rgb: SIMD3<Float>, clamped: Bool) {
        var scene = rgb
        var adjustment = SIMD4<Float>.zero
        if !tone.isEmpty {
            let t = min(max((baseStops - PrintToneTableInfo.firstStops) / PrintToneTableInfo.stepStops, 0), Float(tone.count - 1))
            let low = min(Int(t), tone.count - 2)
            adjustment = tone[low] + (t - Float(low)) * (tone[low + 1] - tone[low])
            if adjustment.w != 0 {
                // As `print_tone_colour` in the Metal source: on the light as a share of the stock's own gray where that is
                // not the scene's. Light with no share of colour to give is left as it is, to the bit.
                if let toneGray { scene /= toneGray }
                let y = (scene * Rec2020.luma).sum()
                let spread = (scene.max() - scene.min()) / max(y, 1e-4)
                let x = min(max((spread - 0.5) * 2, 0), 1)
                scene += adjustment.w * (1 - x * x * (3 - 2 * x)) * (SIMD3(repeating: y) - scene)
                if let toneGray { scene *= toneGray }
            }
        }
        let exposed = GamutCompression.compress(scene * gain)
        let dye: SIMD3<Float>
        if let layerExposure {
            dye = negative.storedSample(layerExposure.address(exposed: exposed))
        } else if let monochromeWeights {
            let gray = (exposed * monochromeWeights).sum()
            dye = negative.sample(encoded: SIMD3(repeating: encoding.encode(gray)))
        } else {
            dye = negative.sample(encoded: SIMD3(encoding.encode(exposed.x), encoding.encode(exposed.y), encoding.encode(exposed.z)))
        }
        let sumDye = dye + offset + SIMD3(adjustment.x, adjustment.y, adjustment.z)
        if let paper = silverPaper {
            return (SIMD3(repeating: paper.light(amount: sumDye.x, range: densityRange, grade: grade)), false)
        }
        let amounts = isMonochrome ? SIMD3(repeating: 0.5 + (sumDye.x - 0.5) * gradeContrast) : sumDye
        let address = LUT3D.clamp(amounts, .zero, .one)
        return (isLayerLog ? print.storedSample(address) : print.sample(encoded: address),
                amounts.min() < 0 || amounts.max() > 1)
    }

    /// Zero-ARC batch sampler over the same response (used by `AutoDetail` and sequence predictors).
    package func withFastSample<R>(_ body: ((SIMD3<Float>, Float) -> (rgb: SIMD3<Float>, clamped: Bool)) -> R) -> R {
        negative.withSampler { negSampler in
            print.withSampler { printSampler in
                tone.withUnsafeBufferPointer { toneBuf in
                    let toneCount = toneBuf.count
                    let tonePtr = toneBuf.baseAddress
                    let maxT = Float(toneCount - 1)
                    let maxLow = toneCount - 2
                    return body { rgb, baseStops in
                        var scene = rgb
                        var adjustment = SIMD4<Float>.zero
                        if toneCount > 0, let tonePtr {
                            let t = min(max((baseStops - PrintToneTableInfo.firstStops) / PrintToneTableInfo.stepStops, 0), maxT)
                            let low = min(Int(t), maxLow)
                            adjustment = tonePtr[low] + (t - Float(low)) * (tonePtr[low &+ 1] - tonePtr[low])
                            if adjustment.w != 0 {
                                if let toneGray { scene /= toneGray }
                                let y = (scene * Rec2020.luma).sum()
                                let spread = (scene.max() - scene.min()) / max(y, 1e-4)
                                let x = min(max((spread - 0.5) * 2, 0), 1)
                                scene += adjustment.w * (1 - x * x * (3 - 2 * x)) * (SIMD3(repeating: y) - scene)
                                if let toneGray { scene *= toneGray }
                            }
                        }
                        let exposed = GamutCompression.compress(scene * gain)
                        let dye: SIMD3<Float>
                        if let layerExposure {
                            dye = negSampler.storedSample(layerExposure.address(exposed: exposed))
                        } else if let monochromeWeights {
                            let gray = (exposed * monochromeWeights).sum()
                            dye = negSampler.sample(encoded: SIMD3(repeating: encoding.encode(gray)))
                        } else {
                            dye = negSampler.sample(encoded: SIMD3(encoding.encode(exposed.x), encoding.encode(exposed.y), encoding.encode(exposed.z)))
                        }
                        let sumDye = dye + offset + SIMD3(adjustment.x, adjustment.y, adjustment.z)
                        if let paper = silverPaper {
                            return (SIMD3(repeating: paper.light(amount: sumDye.x, range: densityRange, grade: grade)), false)
                        }
                        let amounts = isMonochrome ? SIMD3(repeating: 0.5 + (sumDye.x - 0.5) * gradeContrast) : sumDye
                        let address = LUT3D.clamp(amounts, .zero, .one)
                        return (isLayerLog ? printSampler.storedSample(address) : printSampler.sample(encoded: address),
                                amounts.min() < 0 || amounts.max() > 1)
                    }
                }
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
    private let isLayerLog: Bool
    private let layerExposure: LayerExposureFast?
    private let encoding: LogEncoding
    private let isMonochrome: Bool
    private let monochromeWeights: SIMD3<Float>?
    private let silverPaper: BWPaper?
    private let densityRange: Float
    private let grade: PaperGrade
    private let gradeContrast: Float
    private let gain: Float
    private let hasTone: Bool
    private let hasBurn: Bool
    /// The gray a burn takes colour toward where it is not the scene's (`PrintTone.stockGray`), as `PrintPatchResponse` has it.
    private let toneGray: SIMD3<Float>?
    private let offsets: [SIMD3<Float>]
    private let toneTables: [SIMD4<Float>]
    package let levelCount: Int

    package init(resolvedStock resolved: Stock, baseSettings: DevelopSettings, burn: Float,
                 offsets: [SIMD3<Float>], toneTables: [SIMD4<Float>]) {
        negative = resolved.negative
        print = resolved.print
        isLayerLog = resolved.negativeCoordinateSpace == .layerLog
        layerExposure = isLayerLog ? LayerExposureFast(stock: resolved, illuminantID: baseSettings.captureIlluminantID) : nil
        encoding = resolved.negative.encoding
        isMonochrome = resolved.monochrome != nil
        monochromeWeights = resolved.monochrome?.weights(for: baseSettings.monochromeFilter)
        silverPaper = resolved.silverPaper
        densityRange = resolved.densityRange
        grade = baseSettings.paperGrade
        gradeContrast = baseSettings.paperGrade.contrast
        gain = exp2(baseSettings.exposureStops(boxSpeed: resolved.boxSpeed))
        hasTone = baseSettings.tone.isActive
        hasBurn = burn != 0
        toneGray = baseSettings.tone.isActive ? baseSettings.tone.stockGray(stock: resolved, settings: baseSettings) : nil
        self.offsets = offsets
        self.toneTables = toneTables
        levelCount = offsets.count
    }

    package static var toneTableEntries: Int { PrintToneTableInfo.entries }

    package func evaluate(samples: [SIMD3<Float>], weights: [Float], bases: [Float]) -> (sumL: [Float], sumC: [Float]) {
        let levels = levelCount
        var sumL = [Float](repeating: 0, count: levels)
        var sumC = [Float](repeating: 0, count: levels)
        guard levels > 0, !samples.isEmpty else { return (sumL, sumC) }

        let sampleCount = samples.count
        let entries = PrintToneTableInfo.entries
        // The loops below read through raw pointers: a weight and a base for every sample, and with tone a table row for every
        // level. `FramePrint` builds them so; a caller that does not stops here rather than reading past them.
        precondition(weights.count >= sampleCount, "a weight for every sample")
        if hasTone {
            precondition(bases.count >= sampleCount, "a tone base for every sample")
            precondition(toneTables.count >= levels * entries, "a tone table for every level")
        }
        let firstStops = PrintToneTableInfo.firstStops
        let stepStops = PrintToneTableInfo.stepStops
        let maxT = Float(entries - 1)
        let maxLow = entries - 2
        let isLayerLog = self.isLayerLog
        let layerExposure = self.layerExposure
        let encoding = self.encoding
        let isMonochrome = self.isMonochrome
        let monochromeWeights = self.monochromeWeights
        let silverPaper = self.silverPaper
        let densityRange = self.densityRange
        let grade = self.grade
        let gradeContrast = self.gradeContrast
        let gain = self.gain
        let hasTone = self.hasTone
        let hasBurn = self.hasBurn
        let toneGray = self.toneGray

        @inline(__always)
        func lightness(_ y: Float) -> Float {
            let v = min(max(y, 0), 1)
            return v > 0.008856 ? 116 * cbrt(v) - 16 : 903.3 * v
        }

        negative.withSampler { negSampler in
            print.withSampler { printSampler in
                offsets.withUnsafeBufferPointer { offBuf in
                    toneTables.withUnsafeBufferPointer { toneBuf in
                        samples.withUnsafeBufferPointer { sampleBuf in
                            weights.withUnsafeBufferPointer { weightBuf in
                                bases.withUnsafeBufferPointer { baseBuf in
                                    sumL.withUnsafeMutableBufferPointer { lBuf in
                                        sumC.withUnsafeMutableBufferPointer { cBuf in
                                            let offPtr = offBuf.baseAddress!
                                            let tonePtr = toneBuf.baseAddress
                                            let sPtr = sampleBuf.baseAddress!
                                            let wPtr = weightBuf.baseAddress!
                                            let bPtr = baseBuf.baseAddress!
                                            let lOut = lBuf.baseAddress!
                                            let cOut = cBuf.baseAddress!

                                            @inline(__always)
                                            func evalNegative(_ scene: SIMD3<Float>) -> SIMD3<Float> {
                                                let exposed = GamutCompression.compress(scene * gain)
                                                if let layerExposure {
                                                    return negSampler.storedSample(layerExposure.address(exposed: exposed))
                                                } else if let monochromeWeights {
                                                    let gray = (exposed * monochromeWeights).sum()
                                                    return negSampler.sample(encoded: SIMD3(repeating: encoding.encode(gray)))
                                                } else {
                                                    return negSampler.sample(encoded: SIMD3(encoding.encode(exposed.x),
                                                                                            encoding.encode(exposed.y),
                                                                                            encoding.encode(exposed.z)))
                                                }
                                            }

                                            @inline(__always)
                                            func evalPrint(_ sumDye: SIMD3<Float>, weight: Float, level: Int) {
                                                if let paper = silverPaper {
                                                    let light = paper.light(amount: sumDye.x, range: densityRange, grade: grade)
                                                    let y = (SIMD3<Float>(repeating: light) * Rec2020.luma).sum()
                                                    lOut[level] += weight * lightness(y)
                                                } else {
                                                    let amounts = isMonochrome
                                                        ? SIMD3<Float>(repeating: 0.5 + (sumDye.x - 0.5) * gradeContrast)
                                                        : sumDye
                                                    let address = LUT3D.clamp(amounts, .zero, .one)
                                                    let rgb = isLayerLog ? printSampler.storedSample(address) : printSampler.sample(encoded: address)
                                                    lOut[level] += weight * lightness((rgb * Rec2020.luma).sum())
                                                    if amounts.min() < 0 || amounts.max() > 1 {
                                                        cOut[level] += weight
                                                    }
                                                }
                                            }

                                            if hasTone, let tonePtr {
                                                for i in 0..<sampleCount {
                                                    let rgb = sPtr[i]
                                                    let w = wPtr[i]
                                                    let t = min(max((bPtr[i] - firstStops) / stepStops, 0), maxT)
                                                    let low = min(Int(t), maxLow)
                                                    let frac = t - Float(low)
                                                    var desatFactor: Float = 0
                                                    var grayDelta = SIMD3<Float>.zero
                                                    // The light as a share of the stock's own gray, where the tone step follows one.
                                                    var balanced = rgb
                                                    if hasBurn {
                                                        if let toneGray { balanced = rgb / toneGray }
                                                        let y = (balanced * Rec2020.luma).sum()
                                                        let spread = (balanced.max() - balanced.min()) / max(y, 1e-4)
                                                        let sx = min(max((spread - 0.5) * 2, 0), 1)
                                                        desatFactor = 1 - sx * sx * (3 - 2 * sx)
                                                        grayDelta = SIMD3<Float>(repeating: y) - balanced
                                                    }
                                                    if desatFactor == 0 {
                                                        let dye = evalNegative(rgb)
                                                        var rowBase = low
                                                        for lvl in 0..<levels {
                                                            let a0 = tonePtr[rowBase]
                                                            let adj = a0 + frac * (tonePtr[rowBase &+ 1] - a0)
                                                            evalPrint(dye + offPtr[lvl] + SIMD3(adj.x, adj.y, adj.z), weight: w, level: lvl)
                                                            rowBase &+= entries
                                                        }
                                                    } else {
                                                        var hasUnburned = false
                                                        var unburnedDye = SIMD3<Float>.zero
                                                        var lastAdjW: Float = .nan
                                                        var lastDye = SIMD3<Float>.zero
                                                        var rowBase = low
                                                        for lvl in 0..<levels {
                                                            let a0 = tonePtr[rowBase]
                                                            let adj = a0 + frac * (tonePtr[rowBase &+ 1] - a0)
                                                            let dye: SIMD3<Float>
                                                            if adj.w == 0 {
                                                                if !hasUnburned {
                                                                    unburnedDye = evalNegative(rgb)
                                                                    hasUnburned = true
                                                                }
                                                                dye = unburnedDye
                                                            } else if adj.w == lastAdjW {
                                                                dye = lastDye
                                                            } else {
                                                                var scene = balanced + (adj.w * desatFactor) * grayDelta
                                                                if let toneGray { scene *= toneGray }
                                                                dye = evalNegative(scene)
                                                                lastAdjW = adj.w
                                                                lastDye = dye
                                                            }
                                                            evalPrint(dye + offPtr[lvl] + SIMD3(adj.x, adj.y, adj.z), weight: w, level: lvl)
                                                            rowBase &+= entries
                                                        }
                                                    }
                                                }
                                            } else {
                                                for i in 0..<sampleCount {
                                                    let dye = evalNegative(sPtr[i])
                                                    let w = wPtr[i]
                                                    for lvl in 0..<levels {
                                                        evalPrint(dye + offPtr[lvl], weight: w, level: lvl)
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        return (sumL, sumC)
    }
}

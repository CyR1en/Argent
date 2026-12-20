import Accelerate
import Foundation
import simd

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
        let a = Float(Float16(densities[start + i]))
        let b = Float(Float16(densities[start + i + 1]))
        let light = pow(10, -(a + (t - Float(i)) * (b - a)))
        return Float(Float16(light))
    }
}

private struct PatchTransform: Sendable {
    let layerExposure: LayerExposureFast?
    let encoding: LogEncoding
    let monochromeWeights: SIMD3<Float>?
    let logFloor: Float
    let gradeContrast: Float
    let ratingStops: Float
    let layerGain: Float
    let toneGray: SIMD3<Float>?
    let usesSceneRGB: Bool

    init(stock: Stock, settings: DevelopSettings) {
        layerExposure = stock.negativeCoordinateSpace == .layerLog
            ? LayerExposureFast(stock: stock, illuminantID: settings.captureIlluminantID) : nil
        encoding = stock.negative.encoding
        monochromeWeights = stock.monochrome?.weights(for: settings.monochromeFilter)
        logFloor = layerExposure == nil ? min(1e-6, encoding.decode(0)) : 0
        gradeContrast = settings.paperGrade.contrast
        ratingStops = settings.exposureStops(boxSpeed: stock.boxSpeed)
        layerGain = layerExposure == nil ? 1 : exp2(ratingStops)
        usesSceneRGB = layerExposure == nil && monochromeWeights == nil && stock.silverPaper == nil
        toneGray = settings.tone.isActive ? settings.tone.stockGray(stock: stock, settings: settings) : nil
    }

    @inline(__always)
    func encode(_ linear: Float) -> Float {
        let stops = log2(max(linear, logFloor) / encoding.midGray) + ratingStops
        return min(max((stops + encoding.stopsBelowMidGray) / encoding.range, 0), 1)
    }

    @inline(__always)
    func sceneAddress(_ compressed: SIMD3<Float>, unitDomain: Bool) -> SIMD3<Float> {
        let floor = SIMD3(repeating: logFloor)
        let relative = compressed.replacing(with: floor, where: compressed .< floor) / encoding.midGray
        let stops = SIMD3(log2(relative.x), log2(relative.y), log2(relative.z)) + ratingStops
        let encoded = (stops + encoding.stopsBelowMidGray) / encoding.range
        return unitDomain ? encoded : LUT3D.clamp(encoded, .zero, .one)
    }

    @inline(__always)
    func dye(_ scene: SIMD3<Float>, _ negative: LUT3D.Sampler) -> SIMD3<Float> {
        let compressed = GamutCompression.compress(scene)
        if let layerExposure {
            return negative.storedSample(layerExposure.address(exposed: compressed * layerGain))
        } else if let monochromeWeights {
            return negative.storedMonochrome(encode((compressed * monochromeWeights).sum()), diagonal: true)
        } else {
            return negative.storedSample(sceneAddress(compressed, unitDomain: negative.isUnitDomain))
        }
    }

    @inline(__always)
    func printed(_ sumDye: SIMD3<Float>, _ print: LUT3D.Sampler) -> (rgb: SIMD3<Float>, clamped: Bool) {
        if monochromeWeights != nil {
            let density = 0.5 + (sumDye.x - 0.5) * gradeContrast
            return (print.storedMonochrome(density, diagonal: false), density < 0 || density > 1)
        }
        return colorPrint(sumDye, unitDomain: print.isUnitDomain, read: print.storedSample)
    }

    @inline(__always)
    func printed(_ sumDye: SIMD3<Float>, _ print: LUT3D.Sampler, _ printHalf: LUT3D.HalfSampler) -> (rgb: SIMD3<Float>, clamped: Bool) {
        if monochromeWeights != nil {
            let density = 0.5 + (sumDye.x - 0.5) * gradeContrast
            return (print.storedMonochrome(density, diagonal: false), density < 0 || density > 1)
        }
        return colorPrint(sumDye, unitDomain: printHalf.isUnitDomain, read: printHalf.storedSample)
    }

    @inline(__always)
    func colorPrint(_ dye: SIMD3<Float>, unitDomain: Bool, read: (SIMD3<Float>) -> SIMD3<Float>)
        -> (rgb: SIMD3<Float>, clamped: Bool) {
        let address = unitDomain ? dye : LUT3D.clamp(dye, .zero, .one)
        let outside = any((dye .< .zero) .| (dye .> .one))
        return (read(address), outside)
    }
}

package struct PrintPatchResponse: Sendable {
    private let negative: LUT3D
    private let print: LUT3D
    private let transform: PatchTransform
    private let silverPaper: PatchSilverPaper?
    private let offset: SIMD3<Float>
    private let tone: [SIMD4<Float>]

    package init(stock: Stock, settings: DevelopSettings, neededBaseStops: [Float]) throws {
        let resolved = (try? stock.resolved(processID: settings.processID, printMediumID: settings.printMediumID)) ?? stock
        try self.init(resolvedStock: resolved, settings: settings, precomputedNegatives: nil, neededBaseStops: neededBaseStops)
    }

    package init(resolvedStock resolved: Stock, settings: DevelopSettings,
                 precomputedNegatives: PrintTone.NegativeTable?, neededBaseStops: [Float]) throws {
        negative = resolved.negative
        print = resolved.print
        transform = PatchTransform(stock: resolved, settings: settings)
        silverPaper = resolved.silverPaper.map { PatchSilverPaper($0, range: resolved.densityRange, grade: settings.paperGrade) }
        offset = settings.printOffset(for: resolved)
        if settings.tone.isActive {
            var lo: UInt64 = 0, hi: UInt64 = 0
            @inline(__always) func mark(_ i: Int) {
                if i < 64 { lo |= UInt64(1) << UInt64(i) } else { hi |= UInt64(1) << UInt64(i - 64) }
            }
            for base in neededBaseStops {
                let pos = PatchTonePosition(base)
                mark(pos.low)
                mark(pos.low &+ 1)
            }
            tone = try settings.tone.table(resolvedStock: resolved, settings: settings,
                                           precomputedNegatives: precomputedNegatives, neededMask: (lo, hi))
        } else {
            tone = []
        }
        precondition(tone.isEmpty || tone.count == PrintToneTableInfo.entries)
    }

    package init(stock: Stock, settings: DevelopSettings) throws {
        let resolved = (try? stock.resolved(processID: settings.processID, printMediumID: settings.printMediumID)) ?? stock
        try self.init(resolvedStock: resolved, settings: settings, precomputedNegatives: nil)
    }

    package init(resolvedStock resolved: Stock, settings: DevelopSettings,
                 precomputedNegatives: PrintTone.NegativeTable?, neededMask: (UInt64, UInt64)) throws {
        negative = resolved.negative
        print = resolved.print
        transform = PatchTransform(stock: resolved, settings: settings)
        silverPaper = resolved.silverPaper.map { PatchSilverPaper($0, range: resolved.densityRange, grade: settings.paperGrade) }
        offset = settings.printOffset(for: resolved)
        if settings.tone.isActive {
            tone = try settings.tone.table(resolvedStock: resolved, settings: settings,
                                           precomputedNegatives: precomputedNegatives, neededMask: neededMask)
        } else {
            tone = []
        }
        precondition(tone.isEmpty || tone.count == PrintToneTableInfo.entries)
    }

    package init(resolvedStock stock: Stock, settings: DevelopSettings, precomputedNegatives: PrintTone.NegativeTable? = nil) throws {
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
    private func amounts(_ rgb: SIMD3<Float>, _ baseStops: Float, negativeDye: (SIMD3<Float>) -> SIMD3<Float>) -> SIMD3<Float> {
        let adjustment = tone.isEmpty ? .zero : PatchTonePosition(baseStops).adjustment(tone)
        var scene = rgb
        if adjustment.w != 0 {
            scene = PrintTone.takingColour(from: rgb, share: adjustment.w, gray: adjustment.w > 0 ? transform.toneGray : nil)
        }
        let dye = negativeDye(scene) + offset
        return tone.isEmpty ? dye : dye + SIMD3(adjustment.x, adjustment.y, adjustment.z)
    }

    @inline(__always)
    package func sample(_ rgb: SIMD3<Float>, baseStops: Float) -> (rgb: SIMD3<Float>, clamped: Bool) {
        if transform.usesSceneRGB {
            let dye = amounts(rgb, baseStops) { scene in
                negative.storedSample(transform.sceneAddress(GamutCompression.compress(scene), unitDomain: negative.isUnitDomain))
            }
            return transform.colorPrint(dye, unitDomain: print.isUnitDomain, read: print.storedSample)
        }
        let dye = negative.withSampler { sampler in amounts(rgb, baseStops) { transform.dye($0, sampler) } }
        if let silverPaper { return (SIMD3(repeating: silverPaper.light(dye.x)), false) }
        return print.withSampler { transform.printed(dye, $0) }
    }

    package func withFastSample<R>(_ body: ((SIMD3<Float>, Float) -> (rgb: SIMD3<Float>, clamped: Bool)) -> R) -> R {
        negative.withSampler { neg in
            @inline(__always)
            func dye(_ rgb: SIMD3<Float>, _ base: Float) -> SIMD3<Float> {
                amounts(rgb, base) { transform.dye($0, neg) }
            }
            if let silverPaper {
                return body { rgb, base in (SIMD3(repeating: silverPaper.light(dye(rgb, base).x)), false) }
            }
            return print.withSampler { paper in
                body { rgb, base in transform.printed(dye(rgb, base), paper) }
            }
        }
    }

    @inline(__always)
    package func negativeDye(_ rgb: SIMD3<Float>, negSampler: LUT3D.Sampler) -> SIMD3<Float> {
        transform.dye(rgb, negSampler)
    }

    @inline(__always)
    package func sampleFast(_ rgb: SIMD3<Float>, baseStops: Float, cachedNegativeDye: SIMD3<Float>? = nil,
                            negSampler: LUT3D.Sampler, printSampler: LUT3D.Sampler,
                            printHalfSampler: LUT3D.HalfSampler?) -> (rgb: SIMD3<Float>, clamped: Bool) {
        let adjustment = tone.isEmpty ? SIMD4<Float>.zero : PatchTonePosition(baseStops).adjustment(tone)
        let dye: SIMD3<Float>
        if adjustment.w != 0 {
            let scene = PrintTone.takingColour(from: rgb, share: adjustment.w, gray: adjustment.w > 0 ? transform.toneGray : nil)
            dye = transform.dye(scene, negSampler) + offset + SIMD3(adjustment.x, adjustment.y, adjustment.z)
        } else {
            let neg = cachedNegativeDye ?? transform.dye(rgb, negSampler)
            let base = neg + offset
            dye = tone.isEmpty ? base : base + SIMD3(adjustment.x, adjustment.y, adjustment.z)
        }
        if let silverPaper {
            return (SIMD3(repeating: silverPaper.light(dye.x)), false)
        }
        if let printHalfSampler {
            return transform.printed(dye, printSampler, printHalfSampler)
        }
        return transform.printed(dye, printSampler)
    }
}

package struct FastPatchEvaluator: Sendable {
    private let transform: PatchTransform
    private let silverPaper: PatchSilverPaper?
    private let activeToneGray: SIMD3<Float>?

    package init(resolvedStock resolved: Stock, settings: DevelopSettings) {
        transform = PatchTransform(stock: resolved, settings: settings)
        silverPaper = resolved.silverPaper.map { PatchSilverPaper($0, range: resolved.densityRange, grade: settings.paperGrade) }
        activeToneGray = settings.tone.stockGray(stock: resolved, settings: settings)
    }

    package var isFastColorPrint: Bool { silverPaper == nil && transform.monochromeWeights == nil }

    @inline(__always)
    package static func tonePosition(_ baseStops: Float) -> (low: Int, fraction: Float) {
        let p = PatchTonePosition(baseStops)
        return (p.low, p.fraction)
    }

    @inline(__always)
    package static func lightness4(_ yv: SIMD4<Float>) -> SIMD4<Float> {
        let y = simd_max(yv, SIMD4<Float>(repeating: 1e-30))
        let bits = unsafeBitCast(y, to: SIMD4<UInt32>.self)
        let q = (bits &>> 2) &+ (bits &>> 4)
        let div3 = q &+ (q &>> 4) &+ (q &>> 8)
        var r = unsafeBitCast(SIMD4<UInt32>(repeating: 0x54a2fa8c) &- div3, to: SIMD4<Float>.self)
        let one = SIMD4<Float>(repeating: 1)
        let c13 = SIMD4<Float>(repeating: 1.0 / 3.0)
        let c29 = SIMD4<Float>(repeating: 2.0 / 9.0)
        let c1481 = SIMD4<Float>(repeating: 14.0 / 81.0)
        var e = one - y * (r * r * r)
        r *= one + e * (c13 + e * (c29 + e * c1481))
        e = one - y * (r * r * r)
        r *= one + e * (c13 + e * c29)
        let cv = y * (r * r)
        return (SIMD4<Float>(repeating: 903.3) * yv).replacing(
            with: SIMD4<Float>(repeating: 116) * cv - SIMD4<Float>(repeating: 16),
            where: yv .> SIMD4<Float>(repeating: 0.008856)
        )
    }

    @inline(__always)
    package func negativeDye(_ rgb: SIMD3<Float>, negSampler: LUT3D.Sampler) -> SIMD3<Float> {
        transform.dye(rgb, negSampler)
    }

    @inline(__always)
    package func negativeDye(_ rgb: SIMD3<Float>, negHalf: LUT3D.HalfSampler, negSampler: LUT3D.Sampler) -> SIMD3<Float> {
        if transform.monochromeWeights != nil {
            return transform.dye(rgb, negSampler)
        }
        let compressed = GamutCompression.compress(rgb)
        if let layerExposure = transform.layerExposure {
            return negHalf.storedSampleFinite(layerExposure.address(exposed: compressed * transform.layerGain))
        }
        return negHalf.storedSampleFinite(transform.sceneAddress(compressed, unitDomain: negHalf.isUnitDomain))
    }

    @inline(__always)
    package func desatDye(_ rgb: SIMD3<Float>, share: Float, negHalf: LUT3D.HalfSampler, negSampler: LUT3D.Sampler) -> SIMD3<Float> {
        let scene = PrintTone.takingColour(from: rgb, share: share, gray: share > 0 ? activeToneGray : nil)
        return negativeDye(scene, negHalf: negHalf, negSampler: negSampler)
    }

    @inline(__always)
    package func sample(_ rgb: SIMD3<Float>, baseStops: Float, offset: SIMD3<Float>,
                        tone: UnsafePointer<SIMD4<Float>>?, cachedNegativeDye: SIMD3<Float>? = nil,
                        negSampler: LUT3D.Sampler, printSampler: LUT3D.Sampler) -> (rgb: SIMD3<Float>, clamped: Bool) {
        let adjustment: SIMD4<Float>
        if let tone {
            let pos = PatchTonePosition(baseStops)
            let low = tone[pos.low]
            adjustment = low + pos.fraction * (tone[pos.low &+ 1] - low)
        } else {
            adjustment = .zero
        }
        let dye: SIMD3<Float>
        if adjustment.w != 0 {
            let scene = PrintTone.takingColour(from: rgb, share: adjustment.w, gray: adjustment.w > 0 ? activeToneGray : nil)
            dye = transform.dye(scene, negSampler) + offset + SIMD3(adjustment.x, adjustment.y, adjustment.z)
        } else {
            let neg = cachedNegativeDye ?? transform.dye(rgb, negSampler)
            let base = neg + offset
            dye = tone == nil ? base : base + SIMD3(adjustment.x, adjustment.y, adjustment.z)
        }
        if let silverPaper {
            return (SIMD3(repeating: silverPaper.light(dye.x)), false)
        }
        return transform.printed(dye, printSampler)
    }
}

package struct PrintPatchBatch: Sendable {
    private let negative: LUT3D
    private let print: LUT3D
    private let transform: PatchTransform
    private let silverPaper: PatchSilverPaper?
    private let hasTone: Bool
    private let hasBurn: Bool
    private let offsets: [SIMD3<Float>]
    private let toneTables: [SIMD4<Float>]
    private let scaledLayerMatrix: simd_float3x3
    private let scaledLayerLuma: SIMD3<Float>
    package let levelCount: Int

    package init(resolvedStock resolved: Stock, baseSettings: DevelopSettings, burn: Float,
                 offsets: [SIMD3<Float>], toneTables: [SIMD4<Float>]) {
        negative = resolved.negative
        print = resolved.print
        let xform = PatchTransform(stock: resolved, settings: baseSettings)
        transform = xform
        silverPaper = resolved.silverPaper.map { PatchSilverPaper($0, range: resolved.densityRange, grade: baseSettings.paperGrade) }
        hasTone = baseSettings.tone.isActive
        hasBurn = burn != 0 && resolved.monochrome == nil
        self.offsets = offsets
        self.toneTables = toneTables
        if let layer = xform.layerExposure {
            scaledLayerMatrix = layer.scaledMatrix(gain: xform.layerGain)
            scaledLayerLuma = layer.lumaScale(gain: xform.layerGain)
        } else {
            scaledLayerMatrix = matrix_identity_float3x3
            scaledLayerLuma = .zero
        }
        levelCount = offsets.count
    }

    package static var toneTableEntries: Int { PrintToneTableInfo.entries }

    @inline(__always)
    package static func markToneMask(_ baseStops: Float, into mask: inout (UInt64, UInt64)) {
        let low = PatchTonePosition(baseStops).low
        if low < 63 {
            mask.0 |= UInt64(3) &<< UInt64(low)
        } else if low == 63 {
            mask.0 |= UInt64(1) &<< 63
            mask.1 |= 1
        } else {
            mask.1 |= UInt64(3) &<< UInt64(low &- 64)
        }
    }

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

    package func evaluateFast(samples: [SIMD3<Float>], weights: [Float], bases: [Float]) -> (sumL: [Float], sumC: [Float]) {
        guard silverPaper == nil, transform.monochromeWeights == nil, let layer = transform.layerExposure else {
            return evaluate(samples: samples, weights: weights, bases: bases)
        }
        let levels = levelCount
        let nSamp = samples.count
        var sumC = [Float](repeating: 0, count: levels)
        guard levels > 0, nSamp > 0 else { return (sumC, sumC) }

        let entries = PrintToneTableInfo.entries
        precondition(weights.count >= nSamp, "a weight for every sample")
        if hasTone {
            precondition(bases.count >= nSamp, "a tone base for every sample")
            precondition(toneTables.count >= levels * entries, "a tone table for every level")
        }

        var sumL = [Double](repeating: 0, count: levels)
        let scaledMat = scaledLayerMatrix
        let scaledLuma = scaledLayerLuma
        let toneGray = transform.toneGray
        let hasTone = self.hasTone
        let hasBurn = self.hasBurn
        let chunkCap = min(nSamp, 32)
        let bufTotal = chunkCap &* levels
        let logCap = max(levels, chunkCap)

        negative.withSampler { negSampler in
            print.withSampler { printSampler in
                let printIsUnit = printSampler.isUnitDomain
                samples.withUnsafeBufferPointer { sBuf in
                    weights.withUnsafeBufferPointer { wBuf in
                        bases.withUnsafeBufferPointer { bBuf in
                            offsets.withUnsafeBufferPointer { offBuf in
                                toneTables.withUnsafeBufferPointer { toneBuf in
                                    sumL.withUnsafeMutableBufferPointer { lOut in
                                        sumC.withUnsafeMutableBufferPointer { cOut in
                                            let sPtr = sBuf.baseAddress!
                                            let wPtr = wBuf.baseAddress!
                                            let bPtr = bBuf.baseAddress
                                            let offPtr = offBuf.baseAddress!
                                            let tonePtr = toneBuf.baseAddress
                                            let lPtr = lOut.baseAddress!
                                            let cPtr = cOut.baseAddress!

                                            withUnsafeTemporaryAllocation(of: SIMD3<Float>.self, capacity: bufTotal) { dyeBuf in
                                                withUnsafeTemporaryAllocation(of: Float.self, capacity: bufTotal &* 2) { yBuf in
                                                    withUnsafeTemporaryAllocation(of: Float.self, capacity: logCap &* 6) { logBuf in
                                                        withUnsafeTemporaryAllocation(of: Int32.self, capacity: levels) { uIdxBuf in
                                                            let dyePtr = dyeBuf.baseAddress!
                                                            let yPtr = yBuf.baseAddress!
                                                            let cbrtPtr = yPtr + bufTotal
                                                            let logInPtr = logBuf.baseAddress!
                                                            let logOutPtr = logInPtr + logCap &* 3
                                                            let uIdxPtr = uIdxBuf.baseAddress!

                                                            var chunkStart = 0
                                                            while chunkStart < nSamp {
                                                                let chunkCount = min(chunkCap, nSamp &- chunkStart)
                                                                let chunkTotal = chunkCount &* levels

                                                                if !hasTone {
                                                                    for ci in 0..<chunkCount {
                                                                        let s = layer.fastLinearRatio(compressed: GamutCompression.compress(sPtr[chunkStart &+ ci]),
                                                                                                      scaledMatrix: scaledMat, lumaScale: scaledLuma)
                                                                        let o = ci &* 3
                                                                        logInPtr[o] = s.x; logInPtr[o &+ 1] = s.y; logInPtr[o &+ 2] = s.z
                                                                    }
                                                                    var nLogs = Int32(chunkCount &* 3)
                                                                    vvlog2f(logOutPtr, logInPtr, &nLogs)
                                                                    for ci in 0..<chunkCount {
                                                                        let o = ci &* 3
                                                                        let dye = negSampler.storedSample(SIMD3<Float>(logOutPtr[o], logOutPtr[o &+ 1], logOutPtr[o &+ 2]))
                                                                        let rowBase = ci &* levels
                                                                        for level in 0..<levels {
                                                                            dyePtr[rowBase &+ level] = dye + offPtr[level]
                                                                        }
                                                                    }
                                                                } else if !hasBurn {
                                                                    let tPtr = tonePtr!
                                                                    let bsPtr = bPtr!
                                                                    for ci in 0..<chunkCount {
                                                                        let s = layer.fastLinearRatio(compressed: GamutCompression.compress(sPtr[chunkStart &+ ci]),
                                                                                                      scaledMatrix: scaledMat, lumaScale: scaledLuma)
                                                                        let o = ci &* 3
                                                                        logInPtr[o] = s.x; logInPtr[o &+ 1] = s.y; logInPtr[o &+ 2] = s.z
                                                                    }
                                                                    var nLogs = Int32(chunkCount &* 3)
                                                                    vvlog2f(logOutPtr, logInPtr, &nLogs)
                                                                    for ci in 0..<chunkCount {
                                                                        let o = ci &* 3
                                                                        let dye = negSampler.storedSample(SIMD3<Float>(logOutPtr[o], logOutPtr[o &+ 1], logOutPtr[o &+ 2]))
                                                                        let pos = PatchTonePosition(bsPtr[chunkStart &+ ci])
                                                                        let frac = pos.fraction
                                                                        var rowStart = pos.low
                                                                        let rowBase = ci &* levels
                                                                        for level in 0..<levels {
                                                                            let a = tPtr[rowStart]
                                                                            let adj = a + frac * (tPtr[rowStart &+ 1] - a)
                                                                            dyePtr[rowBase &+ level] = dye + offPtr[level] + SIMD3<Float>(adj.x, adj.y, adj.z)
                                                                            rowStart &+= entries
                                                                        }
                                                                    }
                                                                } else {
                                                                    let tPtr = tonePtr!
                                                                    let bsPtr = bPtr!
                                                                    for ci in 0..<chunkCount {
                                                                        let i = chunkStart &+ ci
                                                                        let rgb = sPtr[i]
                                                                        let pos = PatchTonePosition(bsPtr[i])
                                                                        let frac = pos.fraction
                                                                        let balanced = toneGray.map { rgb / $0 } ?? rgb
                                                                        let y0 = (balanced * Rec2020.luma).sum()
                                                                        let spread = (balanced.max() - balanced.min()) / max(y0, 1e-4)
                                                                        let sx = min(max((spread - 0.5) * 2, 0), 1)
                                                                        let desatFactor = 1 - sx * sx * (3 - 2 * sx)
                                                                        let grayDelta: SIMD3<Float>
                                                                        if let toneGray {
                                                                            grayDelta = toneGray * (rgb * Rec2020.luma).sum() - rgb
                                                                        } else {
                                                                            grayDelta = SIMD3<Float>(repeating: y0) - rgb
                                                                        }
                                                                        var rowStart = pos.low
                                                                        let rowBase = ci &* levels
                                                                        if desatFactor == 0 || grayDelta == .zero {
                                                                            let s = layer.fastLinearRatio(compressed: GamutCompression.compress(rgb),
                                                                                                          scaledMatrix: scaledMat, lumaScale: scaledLuma)
                                                                            let dye = negSampler.storedSample(SIMD3<Float>(log2(s.x), log2(s.y), log2(s.z)))
                                                                            for level in 0..<levels {
                                                                                let a = tPtr[rowStart]
                                                                                let adj = a + frac * (tPtr[rowStart &+ 1] - a)
                                                                                dyePtr[rowBase &+ level] = dye + offPtr[level] + SIMD3<Float>(adj.x, adj.y, adj.z)
                                                                                rowStart &+= entries
                                                                            }
                                                                        } else {
                                                                            var lastScene = SIMD3<Float>(repeating: .nan)
                                                                            var uCount = 0
                                                                            for level in 0..<levels {
                                                                                let a = tPtr[rowStart]
                                                                                let adj = a + frac * (tPtr[rowStart &+ 1] - a)
                                                                                let scene = adj.w == 0 ? rgb : rgb + (adj.w * desatFactor) * grayDelta
                                                                                if scene != lastScene {
                                                                                    lastScene = scene
                                                                                    let s = layer.fastLinearRatio(compressed: GamutCompression.compress(scene),
                                                                                                                  scaledMatrix: scaledMat, lumaScale: scaledLuma)
                                                                                    let o = uCount &* 3
                                                                                    logInPtr[o] = s.x; logInPtr[o &+ 1] = s.y; logInPtr[o &+ 2] = s.z
                                                                                    uCount &+= 1
                                                                                }
                                                                                uIdxPtr[level] = Int32(uCount &- 1)
                                                                                dyePtr[rowBase &+ level] = offPtr[level] + SIMD3<Float>(adj.x, adj.y, adj.z)
                                                                                rowStart &+= entries
                                                                            }
                                                                            var nLogs = Int32(uCount &* 3)
                                                                            vvlog2f(logOutPtr, logInPtr, &nLogs)
                                                                            var prevU: Int32 = -1
                                                                            var dye = SIMD3<Float>.zero
                                                                            for level in 0..<levels {
                                                                                let u = uIdxPtr[level]
                                                                                if u != prevU {
                                                                                    prevU = u
                                                                                    let o = Int(u) &* 3
                                                                                    dye = negSampler.storedSample(SIMD3<Float>(logOutPtr[o], logOutPtr[o &+ 1], logOutPtr[o &+ 2]))
                                                                                }
                                                                                dyePtr[rowBase &+ level] += dye
                                                                            }
                                                                        }
                                                                    }
                                                                }

                                                                if printIsUnit {
                                                                    for ci in 0..<chunkCount {
                                                                        let w = wPtr[chunkStart &+ ci]
                                                                        let rowBase = ci &* levels
                                                                        for level in 0..<levels {
                                                                            let idx = rowBase &+ level
                                                                            let sumDye = dyePtr[idx]
                                                                            if any((sumDye .< .zero) .| (sumDye .> .one)) { cPtr[level] += w }
                                                                            let prgb = printSampler.storedSample(sumDye)
                                                                            yPtr[idx] = min(max((prgb * Rec2020.luma).sum(), 0), 1)
                                                                        }
                                                                    }
                                                                } else {
                                                                    for ci in 0..<chunkCount {
                                                                        let w = wPtr[chunkStart &+ ci]
                                                                        let rowBase = ci &* levels
                                                                        for level in 0..<levels {
                                                                            let idx = rowBase &+ level
                                                                            let sumDye = dyePtr[idx]
                                                                            if any((sumDye .< .zero) .| (sumDye .> .one)) { cPtr[level] += w }
                                                                            let prgb = printSampler.storedSample(LUT3D.clamp(sumDye, .zero, .one))
                                                                            yPtr[idx] = min(max((prgb * Rec2020.luma).sum(), 0), 1)
                                                                        }
                                                                    }
                                                                }

                                                                var nTotal = Int32(chunkTotal)
                                                                vvcbrtf(cbrtPtr, yPtr, &nTotal)

                                                                for ci in 0..<chunkCount {
                                                                    let dw = Double(wPtr[chunkStart &+ ci])
                                                                    let rowBase = ci &* levels
                                                                    for level in 0..<levels {
                                                                        let idx = rowBase &+ level
                                                                        let y = yPtr[idx]
                                                                        let lightness = y > 0.008856 ? 116 * cbrtPtr[idx] - 16 : 903.3 * y
                                                                        lPtr[level] += dw * Double(lightness)
                                                                    }
                                                                }

                                                                chunkStart &+= chunkCount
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
            }
        }
        return (sumL.map(Float.init), sumC)
    }

    /// Zero-ARC value-type evaluation plan for `SequenceAims.renderedLinks` fast path.
    /// Avoids retaining `LUT3D`/`Array` per endpoint on worker threads and evaluates directly against pre-opened
    /// `LUT3D.Sampler` + `LUT3D.HalfSampler` and flat offset/tone slabs.
    package struct FastEvalPlan: Sendable {
        let layer: LayerExposureFast
        let scaledLayerMatrix: simd_float3x3
        let scaledLayerLuma: SIMD3<Float>
        let toneGray: SIMD3<Float>?
        let hasTone: Bool
        package let hasBurn: Bool

        package init?(resolvedStock resolved: Stock, baseSettings: DevelopSettings, burn: Float) {
            guard resolved.silverPaper == nil, resolved.monochrome == nil,
                  resolved.negativeCoordinateSpace == .layerLog else { return nil }
            let xform = PatchTransform(stock: resolved, settings: baseSettings)
            guard let layer = xform.layerExposure else { return nil }
            self.layer = layer
            scaledLayerMatrix = layer.scaledMatrix(gain: xform.layerGain)
            scaledLayerLuma = layer.lumaScale(gain: xform.layerGain)
            toneGray = xform.toneGray
            hasTone = baseSettings.tone.isActive
            hasBurn = burn != 0
        }

        private init(layer: LayerExposureFast, scaledLayerMatrix: simd_float3x3,
                     scaledLayerLuma: SIMD3<Float>, toneGray: SIMD3<Float>?,
                     hasTone: Bool, hasBurn: Bool) {
            self.layer = layer
            self.scaledLayerMatrix = scaledLayerMatrix
            self.scaledLayerLuma = scaledLayerLuma
            self.toneGray = toneGray
            self.hasTone = hasTone
            self.hasBurn = hasBurn
        }

        @inline(__always)
        package func with(hasTone: Bool, hasBurn: Bool) -> Self {
            Self(layer: layer, scaledLayerMatrix: scaledLayerMatrix,
                 scaledLayerLuma: scaledLayerLuma,
                 toneGray: hasTone ? toneGray : nil,
                 hasTone: hasTone, hasBurn: hasBurn)
        }

        @inline(__always)
        private static func simd4Cbrt(_ y: SIMD4<Float>) -> SIMD4<Float> {
            let bits = unsafeBitCast(y, to: SIMD4<UInt32>.self)
            let q = (bits &>> 2) &+ (bits &>> 4)
            let div3 = q &+ (q &>> 4) &+ (q &>> 8)
            var r = unsafeBitCast(SIMD4<UInt32>(repeating: 0x54a2fa8c) &- div3, to: SIMD4<Float>.self)
            let one = SIMD4<Float>(repeating: 1)
            let c13 = SIMD4<Float>(repeating: 1.0 / 3.0)
            let c29 = SIMD4<Float>(repeating: 2.0 / 9.0)
            let c1481 = SIMD4<Float>(repeating: 14.0 / 81.0)
            var e = one - y * (r * r * r)
            r *= one + e * (c13 + e * (c29 + e * c1481))
            e = one - y * (r * r * r)
            r *= one + e * (c13 + e * c29)
            return y * (r * r)
        }

        package func evaluate(
            negHalfSampler: LUT3D.HalfSampler,
            printHalfSampler: LUT3D.HalfSampler,
            offsets offPtr: UnsafePointer<SIMD3<Float>>,
            toneTables tonePtr: UnsafePointer<SIMD4<Float>>?,
            toneEntryBase: Int = 0,
            firstBurnEntry: Int = 0,
            firstBurnFallEntry: Int = PrintToneTableInfo.entries,
            tonesIncludeOffset: Bool = false,
            levels: Int,
            samples sPtr: UnsafePointer<SIMD3<Float>>,
            weights wPtr: UnsafePointer<Float>,
            bases bsPtr: UnsafePointer<Float>?,
            sampleCount nSamp: Int,
            totalWeight total: Float,
            first prefix: Int,
            totalLevels: Int
        ) -> (lightness: [Float], clipped: [Float]) {
            guard levels > 0, nSamp > 0 else { return ([], []) }
            let scaledMat = scaledLayerMatrix
            let scaledLuma = scaledLayerLuma
            let toneGray = self.toneGray
            let hasTone = self.hasTone
            let hasBurn = self.hasBurn
            let printIsUnit = printHalfSampler.isUnitDomain

            let thresh = SIMD4<Float>(repeating: 0.008856)
            let v116 = SIMD4<Float>(repeating: 116)
            let v16 = SIMD4<Float>(repeating: 16)
            let v903 = SIMD4<Float>(repeating: 903.3)
            let vTiny = SIMD4<Float>(repeating: 1e-30)

            @inline(__always) func align16(_ n: Int) -> Int { (n &+ 15) & ~15 }
            let chunkCap = min(nSamp, hasBurn ? 32 : 16)
            let maxU = hasBurn ? (chunkCap &* 3) : chunkCap
            let lOff = 0
            let cOff = align16(levels &* MemoryLayout<Double>.stride)
            let logInOff = align16(cOff &+ levels &* MemoryLayout<Float>.stride)
            let logOutOff = logInOff &+ maxU &* 3 &* MemoryLayout<Float>.stride
            let fbLogInOff = logOutOff &+ maxU &* 3 &* MemoryLayout<Float>.stride
            let fbLogOutOff = fbLogInOff &+ (hasBurn ? levels &* 3 : 0) &* MemoryLayout<Float>.stride
            let fbDyeOff = align16(fbLogOutOff &+ (hasBurn ? levels &* 3 : 0) &* MemoryLayout<Float>.stride)
            let fbIdxOff = fbDyeOff &+ (hasBurn ? levels : 0) &* MemoryLayout<SIMD3<Float>>.stride
            let metaOff = align16(fbIdxOff &+ (hasBurn ? levels : 0) &* MemoryLayout<Int32>.stride)
            let totalBytes = metaOff &+ (hasBurn ? chunkCap &* 28 : 0)

            return withUnsafeTemporaryAllocation(byteCount: totalBytes, alignment: 16) { raw in
                let base = raw.baseAddress!
                let lPtr = base.advanced(by: lOff).assumingMemoryBound(to: Double.self)
                let cPtr = base.advanced(by: cOff).assumingMemoryBound(to: Float.self)
                let logInPtr = base.advanced(by: logInOff).assumingMemoryBound(to: Float.self)
                let logOutPtr = base.advanced(by: logOutOff).assumingMemoryBound(to: Float.self)
                for l in 0..<levels { lPtr[l] = 0; cPtr[l] = 0 }

                @inline(__always) func accumY4(_ yv: SIMD4<Float>, _ oob: SIMDMask<SIMD4<Int32>>, level: Int, vW: SIMD4<Float>, vDW: SIMD4<Double>) {
                    let curC = UnsafeRawPointer(cPtr + level).loadUnaligned(as: SIMD4<Float>.self)
                    UnsafeMutableRawPointer(cPtr + level).storeBytes(of: curC + SIMD4<Float>.zero.replacing(with: vW, where: oob), as: SIMD4<Float>.self)
                    let cv = Self.simd4Cbrt(simd_max(yv, vTiny))
                    let lv = (v903 * yv).replacing(with: v116 * cv - v16, where: yv .> thresh)
                    let cur = UnsafeRawPointer(lPtr + level).loadUnaligned(as: SIMD4<Double>.self)
                    UnsafeMutableRawPointer(lPtr + level).storeBytes(of: cur + SIMD4<Double>(lv) * vDW, as: SIMD4<Double>.self)
                }

                @inline(__always) func accumY1(_ y: Float, level: Int, dw: Double) {
                    let lightness = y > 0.008856 ? 116 * cbrtf(y) - 16 : 903.3 * y
                    lPtr[level] += dw * Double(lightness)
                }

                var chunkStart = 0
                if !hasTone {
                    while chunkStart < nSamp {
                        let chunkCount = min(chunkCap, nSamp &- chunkStart)
                        for ci in 0..<chunkCount {
                            let s = layer.fastLinearRatio(compressed: GamutCompression.compress(sPtr[chunkStart &+ ci]),
                                                          scaledMatrix: scaledMat, lumaScale: scaledLuma)
                            let o = ci &* 3
                            logInPtr[o] = s.x; logInPtr[o &+ 1] = s.y; logInPtr[o &+ 2] = s.z
                        }
                        var nLogs = Int32(chunkCount &* 3)
                        vvlog2f(logOutPtr, logInPtr, &nLogs)
                        for ci in 0..<chunkCount {
                            let o = ci &* 3
                            let dye = negHalfSampler.storedSampleFinite(SIMD3<Float>(logOutPtr[o], logOutPtr[o &+ 1], logOutPtr[o &+ 2]))
                            let w = wPtr[chunkStart &+ ci]
                            let dw = Double(w)
                            let vW = SIMD4<Float>(repeating: w)
                            let vDW = SIMD4<Double>(repeating: dw)
                            var level = 0
                            if printIsUnit {
                                while level &+ 4 <= levels {
                                    let d0 = dye + offPtr[level]
                                    let d1 = dye + offPtr[level &+ 1]
                                    let d2 = dye + offPtr[level &+ 2]
                                    let d3 = dye + offPtr[level &+ 3]
                                    let (yv, oob) = printHalfSampler.storedUnitLumaFinite4(d0, d1, d2, d3)
                                    accumY4(yv, oob, level: level, vW: vW, vDW: vDW)
                                    level &+= 4
                                }
                                while level < levels {
                                    let sumDye = dye + offPtr[level]
                                    if any((sumDye .< .zero) .| (sumDye .> .one)) { cPtr[level] += w }
                                    accumY1(min(max(printHalfSampler.storedUnitLumaFinite(sumDye), 0), 1), level: level, dw: dw)
                                    level &+= 1
                                }
                            } else {
                                while level < levels {
                                    let sumDye = dye + offPtr[level]
                                    if any((sumDye .< .zero) .| (sumDye .> .one)) { cPtr[level] += w }
                                    let prgb = printHalfSampler.storedSampleFinite(simd_clamp(sumDye, .zero, .one))
                                    accumY1(min(max((prgb * Rec2020.luma).sum(), 0), 1), level: level, dw: dw)
                                    level &+= 1
                                }
                            }
                        }
                        chunkStart &+= chunkCount
                    }
                } else if !hasBurn {
                    let tPtr = tonePtr!
                    let bPtr = bsPtr!
                    while chunkStart < nSamp {
                        let chunkCount = min(chunkCap, nSamp &- chunkStart)
                        for ci in 0..<chunkCount {
                            let s = layer.fastLinearRatio(compressed: GamutCompression.compress(sPtr[chunkStart &+ ci]),
                                                          scaledMatrix: scaledMat, lumaScale: scaledLuma)
                            let o = ci &* 3
                            logInPtr[o] = s.x; logInPtr[o &+ 1] = s.y; logInPtr[o &+ 2] = s.z
                        }
                        var nLogs = Int32(chunkCount &* 3)
                        vvlog2f(logOutPtr, logInPtr, &nLogs)
                        for ci in 0..<chunkCount {
                            let o = ci &* 3
                            let dye = negHalfSampler.storedSampleFinite(SIMD3<Float>(logOutPtr[o], logOutPtr[o &+ 1], logOutPtr[o &+ 2]))
                            let i = chunkStart &+ ci
                            let pos = PatchTonePosition(bPtr[i])
                            let frac = pos.fraction
                            let row0 = tPtr + (pos.low &- toneEntryBase) &* levels
                            let row1 = row0 + levels
                            let w = wPtr[i]
                            let dw = Double(w)
                            let vW = SIMD4<Float>(repeating: w)
                            let vDW = SIMD4<Double>(repeating: dw)
                            var level = 0
                            if printIsUnit {
                                if tonesIncludeOffset {
                                    let vDX = SIMD4<Float>(repeating: dye.x)
                                    let vDY = SIMD4<Float>(repeating: dye.y)
                                    let vDZ = SIMD4<Float>(repeating: dye.z)
                                    while level &+ 4 <= levels {
                                        let a0 = row0[level]; let adj0 = a0 + frac * (row1[level] - a0)
                                        let a1 = row0[level &+ 1]; let adj1 = a1 + frac * (row1[level &+ 1] - a1)
                                        let a2 = row0[level &+ 2]; let adj2 = a2 + frac * (row1[level &+ 2] - a2)
                                        let a3 = row0[level &+ 3]; let adj3 = a3 + frac * (row1[level &+ 3] - a3)
                                        let (yv, oob) = printHalfSampler.storedUnitLumaSoA4(
                                            vDX + SIMD4(adj0.x, adj1.x, adj2.x, adj3.x),
                                            vDY + SIMD4(adj0.y, adj1.y, adj2.y, adj3.y),
                                            vDZ + SIMD4(adj0.z, adj1.z, adj2.z, adj3.z)
                                        )
                                        accumY4(yv, oob, level: level, vW: vW, vDW: vDW)
                                        level &+= 4
                                    }
                                    while level < levels {
                                        let a = row0[level]
                                        let adj = a + frac * (row1[level] - a)
                                        let sumDye = dye + SIMD3<Float>(adj.x, adj.y, adj.z)
                                        if any((sumDye .< .zero) .| (sumDye .> .one)) { cPtr[level] += w }
                                        accumY1(min(max(printHalfSampler.storedUnitLumaFinite(sumDye), 0), 1), level: level, dw: dw)
                                        level &+= 1
                                    }
                                } else {
                                    while level &+ 4 <= levels {
                                        let a0 = row0[level]; let adj0 = a0 + frac * (row1[level] - a0)
                                        let a1 = row0[level &+ 1]; let adj1 = a1 + frac * (row1[level &+ 1] - a1)
                                        let a2 = row0[level &+ 2]; let adj2 = a2 + frac * (row1[level &+ 2] - a2)
                                        let a3 = row0[level &+ 3]; let adj3 = a3 + frac * (row1[level &+ 3] - a3)
                                        let d0 = dye + offPtr[level] + SIMD3<Float>(adj0.x, adj0.y, adj0.z)
                                        let d1 = dye + offPtr[level &+ 1] + SIMD3<Float>(adj1.x, adj1.y, adj1.z)
                                        let d2 = dye + offPtr[level &+ 2] + SIMD3<Float>(adj2.x, adj2.y, adj2.z)
                                        let d3 = dye + offPtr[level &+ 3] + SIMD3<Float>(adj3.x, adj3.y, adj3.z)
                                        let (yv, oob) = printHalfSampler.storedUnitLumaFinite4(d0, d1, d2, d3)
                                        accumY4(yv, oob, level: level, vW: vW, vDW: vDW)
                                        level &+= 4
                                    }
                                    while level < levels {
                                        let a = row0[level]
                                        let adj = a + frac * (row1[level] - a)
                                        let sumDye = dye + offPtr[level] + SIMD3<Float>(adj.x, adj.y, adj.z)
                                        if any((sumDye .< .zero) .| (sumDye .> .one)) { cPtr[level] += w }
                                        accumY1(min(max(printHalfSampler.storedUnitLumaFinite(sumDye), 0), 1), level: level, dw: dw)
                                        level &+= 1
                                    }
                                }
                            } else {
                                while level < levels {
                                    let a = row0[level]
                                    let adj = a + frac * (row1[level] - a)
                                    let sumDye = tonesIncludeOffset
                                        ? (dye + SIMD3<Float>(adj.x, adj.y, adj.z))
                                        : (dye + offPtr[level] + SIMD3<Float>(adj.x, adj.y, adj.z))
                                    if any((sumDye .< .zero) .| (sumDye .> .one)) { cPtr[level] += w }
                                    let prgb = printHalfSampler.storedSampleFinite(simd_clamp(sumDye, .zero, .one))
                                    accumY1(min(max((prgb * Rec2020.luma).sum(), 0), 1), level: level, dw: dw)
                                    level &+= 1
                                }
                            }
                        }
                        chunkStart &+= chunkCount
                    }
                } else {
                    let tPtr = tonePtr!
                    let bPtr = bsPtr!
                    let fbLogIn = base.advanced(by: fbLogInOff).assumingMemoryBound(to: Float.self)
                    let fbLogOut = base.advanced(by: fbLogOutOff).assumingMemoryBound(to: Float.self)
                    let fbDye = base.advanced(by: fbDyeOff).assumingMemoryBound(to: SIMD3<Float>.self)
                    let fbIdx = base.advanced(by: fbIdxOff).assumingMemoryBound(to: Int32.self)
                    let mIdx0 = base.advanced(by: metaOff).assumingMemoryBound(to: Int32.self)
                    let mLow = mIdx0 + chunkCap
                    let mFrac = UnsafeMutableRawPointer(mLow + chunkCap).assumingMemoryBound(to: Float.self)
                    let mT0 = mFrac + chunkCap
                    let mInvS = mT0 + chunkCap
                    let mDF = mInvS + chunkCap
                    let mKind = UnsafeMutableRawPointer(mDF + chunkCap).assumingMemoryBound(to: UInt8.self)

                    let minRatio = SIMD3<Float>(exp2(negHalfSampler.domainMin.x), exp2(negHalfSampler.domainMin.y), exp2(negHalfSampler.domainMin.z)) * 1.0001
                    let maxRatio = SIMD3<Float>(exp2(negHalfSampler.domainMax.x), exp2(negHalfSampler.domainMax.y), exp2(negHalfSampler.domainMax.z)) * 0.9999
                    var tetCache = LUT3D.HalfSampler.TetCache()

                    @inline(__always)
                    func evalPrintSoA4(_ r: SIMD4<Float>, _ g: SIMD4<Float>, _ b: SIMD4<Float>,
                                       level: Int, w: Float, dw: Double, vW: SIMD4<Float>, vDW: SIMD4<Double>) {
                        if printIsUnit {
                            let (yv, oob) = printHalfSampler.storedUnitLumaSoA4(r, g, b)
                            accumY4(yv, oob, level: level, vW: vW, vDW: vDW)
                        } else {
                            for k in 0..<4 {
                                let sumDye = SIMD3<Float>(r[k], g[k], b[k])
                                if any((sumDye .< .zero) .| (sumDye .> .one)) { cPtr[level &+ k] += w }
                                let prgb = printHalfSampler.storedSampleFinite(simd_clamp(sumDye, .zero, .one))
                                accumY1(min(max((prgb * Rec2020.luma).sum(), 0), 1), level: level &+ k, dw: dw)
                            }
                        }
                    }

                    @inline(__always)
                    func evalPrint1(_ sumDye: SIMD3<Float>, level: Int, w: Float, dw: Double) {
                        if any((sumDye .< .zero) .| (sumDye .> .one)) { cPtr[level] += w }
                        if printIsUnit {
                            accumY1(min(max(printHalfSampler.storedUnitLumaFinite(sumDye), 0), 1), level: level, dw: dw)
                        } else {
                            let prgb = printHalfSampler.storedSampleFinite(simd_clamp(sumDye, .zero, .one))
                            accumY1(min(max((prgb * Rec2020.luma).sum(), 0), 1), level: level, dw: dw)
                        }
                    }

                    while chunkStart < nSamp {
                        let chunkCount = min(chunkCap, nSamp &- chunkStart)
                        var nU = 0
                        for ci in 0..<chunkCount {
                            let i = chunkStart &+ ci
                            let rgb = sPtr[i]
                            let pos = PatchTonePosition(bPtr[i])
                            let low = pos.low
                            let frac = pos.fraction
                            mLow[ci] = Int32(low)
                            mFrac[ci] = frac
                            if low &+ 1 < firstBurnEntry {
                                let s = layer.fastLinearRatio(compressed: GamutCompression.compress(rgb),
                                                              scaledMatrix: scaledMat, lumaScale: scaledLuma)
                                let o = nU &* 3
                                logInPtr[o] = s.x; logInPtr[o &+ 1] = s.y; logInPtr[o &+ 2] = s.z
                                mIdx0[ci] = Int32(nU); mKind[ci] = 0; nU &+= 1
                                continue
                            }
                            let balanced = toneGray.map { rgb / $0 } ?? rgb
                            let y0 = (balanced * Rec2020.luma).sum()
                            let spread = (balanced.max() - balanced.min()) / max(y0, 1e-4)
                            let sx = min(max((spread - 0.5) * 2, 0), 1)
                            let desatFactor = 1 - sx * sx * (3 - 2 * sx)
                            let grayDelta: SIMD3<Float>
                            if let toneGray {
                                grayDelta = toneGray * (rgb * Rec2020.luma).sum() - rgb
                            } else {
                                grayDelta = SIMD3<Float>(repeating: y0) - rgb
                            }
                            if desatFactor == 0 || grayDelta == .zero {
                                let s = layer.fastLinearRatio(compressed: GamutCompression.compress(rgb),
                                                              scaledMatrix: scaledMat, lumaScale: scaledLuma)
                                let o = nU &* 3
                                logInPtr[o] = s.x; logInPtr[o &+ 1] = s.y; logInPtr[o &+ 2] = s.z
                                mIdx0[ci] = Int32(nU); mKind[ci] = 0; nU &+= 1
                                continue
                            }
                            let row0 = tPtr + (low &- toneEntryBase) &* levels
                            let row1 = row0 + levels
                            let isMonotonic = (low &+ 1 < firstBurnFallEntry)
                            if isMonotonic {
                                let wA = row0[0].w + frac * (row1[0].w - row0[0].w)
                                let wB = row0[levels &- 1].w + frac * (row1[levels &- 1].w - row0[levels &- 1].w)
                                let tA = wA * desatFactor
                                let tB = wB * desatFactor
                                if tA == tB {
                                    let scene = tA == 0 ? rgb : rgb + tA * grayDelta
                                    let s = layer.fastLinearRatio(compressed: GamutCompression.compress(scene),
                                                                  scaledMatrix: scaledMat, lumaScale: scaledLuma)
                                    let o = nU &* 3
                                    logInPtr[o] = s.x; logInPtr[o &+ 1] = s.y; logInPtr[o &+ 2] = s.z
                                    mIdx0[ci] = Int32(nU); mKind[ci] = 0; nU &+= 1
                                    continue
                                }
                                let rgbMax = rgb.max()
                                let endRGB = rgb + grayDelta
                                let endMax = endRGB.max()
                                let noGamutComp = rgbMax > 0 && rgb.min() > rgbMax * 0.125
                                    && endMax > 0 && endRGB.min() > endMax * 0.125
                                if noGamutComp {
                                    let e0 = scaledMat * rgb
                                    let eDelta = scaledMat * grayDelta
                                    let luma0 = simd_dot(rgb, Rec2020.luma)
                                    let lumaDelta = simd_dot(grayDelta, Rec2020.luma)
                                    let s0 = layer.fastLinearRatioFromEB(e: tA == 0 ? e0 : (e0 + tA * eDelta),
                                                                         eb: max(0, luma0 + tA * lumaDelta) * scaledLuma)
                                    let s1 = layer.fastLinearRatioFromEB(e: tB == 0 ? e0 : (e0 + tB * eDelta),
                                                                         eb: max(0, luma0 + tB * lumaDelta) * scaledLuma)
                                    if all(s0 .> minRatio) && all(s1 .> minRatio) && all(s0 .< maxRatio) && all(s1 .< maxRatio) {
                                        let o0 = nU &* 3
                                        logInPtr[o0] = s0.x; logInPtr[o0 &+ 1] = s0.y; logInPtr[o0 &+ 2] = s0.z
                                        let o1 = (nU &+ 1) &* 3
                                        logInPtr[o1] = s1.x; logInPtr[o1 &+ 1] = s1.y; logInPtr[o1 &+ 2] = s1.z
                                        mIdx0[ci] = Int32(nU)
                                        mT0[ci] = tA
                                        mInvS[ci] = 1.0 / (tB - tA)
                                        mDF[ci] = desatFactor
                                        let ratio = simd_max(s0 / s1, s1 / s0)
                                        if all(ratio .<= 1.005) {
                                            mKind[ci] = 1
                                            nU &+= 2
                                        } else if all(ratio .<= 1.15) {
                                            let tM = 0.5 * (tA + tB)
                                            let sM = layer.fastLinearRatioFromEB(e: e0 + tM * eDelta,
                                                                                 eb: max(0, luma0 + tM * lumaDelta) * scaledLuma)
                                            let o2 = (nU &+ 2) &* 3
                                            logInPtr[o2] = sM.x; logInPtr[o2 &+ 1] = sM.y; logInPtr[o2 &+ 2] = sM.z
                                            mKind[ci] = 2
                                            nU &+= 3
                                        } else {
                                            mKind[ci] = 3
                                            mDF[ci] = desatFactor
                                        }
                                        continue
                                    }
                                }
                            }
                            mKind[ci] = 3
                            mDF[ci] = desatFactor
                        }

                        if nU > 0 {
                            var nLogs = Int32(nU &* 3)
                            vvlog2f(logOutPtr, logInPtr, &nLogs)
                        }

                        for ci in 0..<chunkCount {
                            let i = chunkStart &+ ci
                            let w = wPtr[i]
                            let dw = Double(w)
                            let vW = SIMD4<Float>(repeating: w)
                            let vDW = SIMD4<Double>(repeating: dw)
                            let low = Int(mLow[ci])
                            let frac = mFrac[ci]
                            let row0 = tPtr + (low &- toneEntryBase) &* levels
                            let row1 = row0 + levels
                            let kind = mKind[ci]

                            if kind == 0 {
                                let o = Int(mIdx0[ci]) &* 3
                                let dye = tetCache.sampleFinite(SIMD3<Float>(logOutPtr[o], logOutPtr[o &+ 1], logOutPtr[o &+ 2]),
                                                                from: negHalfSampler)
                                let vDX = SIMD4<Float>(repeating: dye.x)
                                let vDY = SIMD4<Float>(repeating: dye.y)
                                let vDZ = SIMD4<Float>(repeating: dye.z)
                                var level = 0
                                if tonesIncludeOffset {
                                    while level &+ 4 <= levels {
                                        let a0 = row0[level]; let adj0 = a0 + frac * (row1[level] - a0)
                                        let a1 = row0[level &+ 1]; let adj1 = a1 + frac * (row1[level &+ 1] - a1)
                                        let a2 = row0[level &+ 2]; let adj2 = a2 + frac * (row1[level &+ 2] - a2)
                                        let a3 = row0[level &+ 3]; let adj3 = a3 + frac * (row1[level &+ 3] - a3)
                                        evalPrintSoA4(
                                            vDX + SIMD4(adj0.x, adj1.x, adj2.x, adj3.x),
                                            vDY + SIMD4(adj0.y, adj1.y, adj2.y, adj3.y),
                                            vDZ + SIMD4(adj0.z, adj1.z, adj2.z, adj3.z),
                                            level: level, w: w, dw: dw, vW: vW, vDW: vDW
                                        )
                                        level &+= 4
                                    }
                                    while level < levels {
                                        let a = row0[level]; let adj = a + frac * (row1[level] - a)
                                        evalPrint1(dye + SIMD3<Float>(adj.x, adj.y, adj.z), level: level, w: w, dw: dw)
                                        level &+= 1
                                    }
                                } else {
                                    while level &+ 4 <= levels {
                                        let a0 = row0[level]; let adj0 = a0 + frac * (row1[level] - a0)
                                        let a1 = row0[level &+ 1]; let adj1 = a1 + frac * (row1[level &+ 1] - a1)
                                        let a2 = row0[level &+ 2]; let adj2 = a2 + frac * (row1[level &+ 2] - a2)
                                        let a3 = row0[level &+ 3]; let adj3 = a3 + frac * (row1[level &+ 3] - a3)
                                        let o0 = offPtr[level], o1 = offPtr[level &+ 1], o2 = offPtr[level &+ 2], o3 = offPtr[level &+ 3]
                                        evalPrintSoA4(
                                            vDX + SIMD4(o0.x + adj0.x, o1.x + adj1.x, o2.x + adj2.x, o3.x + adj3.x),
                                            vDY + SIMD4(o0.y + adj0.y, o1.y + adj1.y, o2.y + adj2.y, o3.y + adj3.y),
                                            vDZ + SIMD4(o0.z + adj0.z, o1.z + adj1.z, o2.z + adj2.z, o3.z + adj3.z),
                                            level: level, w: w, dw: dw, vW: vW, vDW: vDW
                                        )
                                        level &+= 4
                                    }
                                    while level < levels {
                                        let a = row0[level]; let adj = a + frac * (row1[level] - a)
                                        evalPrint1(dye + offPtr[level] + SIMD3<Float>(adj.x, adj.y, adj.z), level: level, w: w, dw: dw)
                                        level &+= 1
                                    }
                                }
                                continue
                            }

                            if kind == 1 || kind == 2 {
                                let o0 = Int(mIdx0[ci]) &* 3
                                let o1 = o0 &+ 3
                                let rA = tetCache.sampleRawWithTet(SIMD3<Float>(logOutPtr[o0], logOutPtr[o0 &+ 1], logOutPtr[o0 &+ 2]), from: negHalfSampler)
                                let rB = tetCache.sampleRawWithTet(SIMD3<Float>(logOutPtr[o1], logOutPtr[o1 &+ 1], logOutPtr[o1 &+ 2]), from: negHalfSampler)
                                if rA.base == rB.base && rA.o1 == rB.o1 && rA.o2 == rB.o2 {
                                    let t0 = mT0[ci], invS = mInvS[ci], df = mDF[ci]
                                    let vDF = SIMD4<Float>(repeating: df * invS)
                                    let vOff = SIMD4<Float>(repeating: -t0 * invS)
                                    if kind == 1 {
                                        let dA = rA.raw, dD = rB.raw - rA.raw
                                        var level = 0
                                        while level &+ 4 <= levels {
                                            let a0 = row0[level]; let adj0 = a0 + frac * (row1[level] - a0)
                                            let a1 = row0[level &+ 1]; let adj1 = a1 + frac * (row1[level &+ 1] - a1)
                                            let a2 = row0[level &+ 2]; let adj2 = a2 + frac * (row1[level &+ 2] - a2)
                                            let a3 = row0[level &+ 3]; let adj3 = a3 + frac * (row1[level &+ 3] - a3)
                                            let uv = SIMD4<Float>(adj0.w, adj1.w, adj2.w, adj3.w) * vDF + vOff
                                            let ndR = simd_float(simd_half(dA.x + uv * dD.x))
                                            let ndG = simd_float(simd_half(dA.y + uv * dD.y))
                                            let ndB = simd_float(simd_half(dA.z + uv * dD.z))
                                            if tonesIncludeOffset {
                                                evalPrintSoA4(
                                                    ndR + SIMD4(adj0.x, adj1.x, adj2.x, adj3.x),
                                                    ndG + SIMD4(adj0.y, adj1.y, adj2.y, adj3.y),
                                                    ndB + SIMD4(adj0.z, adj1.z, adj2.z, adj3.z),
                                                    level: level, w: w, dw: dw, vW: vW, vDW: vDW
                                                )
                                            } else {
                                                let o0 = offPtr[level], o1 = offPtr[level &+ 1], o2 = offPtr[level &+ 2], o3 = offPtr[level &+ 3]
                                                evalPrintSoA4(
                                                    ndR + SIMD4(o0.x + adj0.x, o1.x + adj1.x, o2.x + adj2.x, o3.x + adj3.x),
                                                    ndG + SIMD4(o0.y + adj0.y, o1.y + adj1.y, o2.y + adj2.y, o3.y + adj3.y),
                                                    ndB + SIMD4(o0.z + adj0.z, o1.z + adj1.z, o2.z + adj2.z, o3.z + adj3.z),
                                                    level: level, w: w, dw: dw, vW: vW, vDW: vDW
                                                )
                                            }
                                            level &+= 4
                                        }
                                        while level < levels {
                                            let a = row0[level]; let adj = a + frac * (row1[level] - a)
                                            let u = (adj.w * df - t0) * invS
                                            let nd = dA + u * dD
                                            let hnd = SIMD3<Float>(Float(Float16(nd.x)), Float(Float16(nd.y)), Float(Float16(nd.z)))
                                            let sumDye = tonesIncludeOffset
                                                ? (hnd + SIMD3<Float>(adj.x, adj.y, adj.z))
                                                : (hnd + offPtr[level] + SIMD3<Float>(adj.x, adj.y, adj.z))
                                            evalPrint1(sumDye, level: level, w: w, dw: dw)
                                            level &+= 1
                                        }
                                        continue
                                    } else {
                                        let o2 = o1 &+ 3
                                        let rM = tetCache.sampleRawWithTet(SIMD3<Float>(logOutPtr[o2], logOutPtr[o2 &+ 1], logOutPtr[o2 &+ 2]), from: negHalfSampler)
                                        if rM.base == rA.base && rM.o1 == rA.o1 && rM.o2 == rA.o2 {
                                            let dA = rA.raw, dD = rB.raw - rA.raw
                                            let dQ = 4 * (rM.raw - 0.5 * (rA.raw + rB.raw))
                                            var level = 0
                                            while level &+ 4 <= levels {
                                                let a0 = row0[level]; let adj0 = a0 + frac * (row1[level] - a0)
                                                let a1 = row0[level &+ 1]; let adj1 = a1 + frac * (row1[level &+ 1] - a1)
                                                let a2 = row0[level &+ 2]; let adj2 = a2 + frac * (row1[level &+ 2] - a2)
                                                let a3 = row0[level &+ 3]; let adj3 = a3 + frac * (row1[level &+ 3] - a3)
                                                let uv = SIMD4<Float>(adj0.w, adj1.w, adj2.w, adj3.w) * vDF + vOff
                                                let qv = uv * (SIMD4<Float>.one - uv)
                                                let ndR = simd_float(simd_half(dA.x + uv * dD.x + qv * dQ.x))
                                                let ndG = simd_float(simd_half(dA.y + uv * dD.y + qv * dQ.y))
                                                let ndB = simd_float(simd_half(dA.z + uv * dD.z + qv * dQ.z))
                                                if tonesIncludeOffset {
                                                    evalPrintSoA4(
                                                        ndR + SIMD4(adj0.x, adj1.x, adj2.x, adj3.x),
                                                        ndG + SIMD4(adj0.y, adj1.y, adj2.y, adj3.y),
                                                        ndB + SIMD4(adj0.z, adj1.z, adj2.z, adj3.z),
                                                        level: level, w: w, dw: dw, vW: vW, vDW: vDW
                                                    )
                                                } else {
                                                    let o0 = offPtr[level], o1 = offPtr[level &+ 1], o2 = offPtr[level &+ 2], o3 = offPtr[level &+ 3]
                                                    evalPrintSoA4(
                                                        ndR + SIMD4(o0.x + adj0.x, o1.x + adj1.x, o2.x + adj2.x, o3.x + adj3.x),
                                                        ndG + SIMD4(o0.y + adj0.y, o1.y + adj1.y, o2.y + adj2.y, o3.y + adj3.y),
                                                        ndB + SIMD4(o0.z + adj0.z, o1.z + adj1.z, o2.z + adj2.z, o3.z + adj3.z),
                                                        level: level, w: w, dw: dw, vW: vW, vDW: vDW
                                                    )
                                                }
                                                level &+= 4
                                            }
                                            while level < levels {
                                                let a = row0[level]; let adj = a + frac * (row1[level] - a)
                                                let u = (adj.w * df - t0) * invS
                                                let nd = dA + u * dD + (u * (1 - u)) * dQ
                                                let hnd = SIMD3<Float>(Float(Float16(nd.x)), Float(Float16(nd.y)), Float(Float16(nd.z)))
                                                let sumDye = tonesIncludeOffset
                                                    ? (hnd + SIMD3<Float>(adj.x, adj.y, adj.z))
                                                    : (hnd + offPtr[level] + SIMD3<Float>(adj.x, adj.y, adj.z))
                                                evalPrint1(sumDye, level: level, w: w, dw: dw)
                                                level &+= 1
                                            }
                                            continue
                                        }
                                    }
                                }
                            }

                            // Exact batched fallback for cross-tetrahedron, gamut-compressed, or burn-fall samples.
                            let rgb = sPtr[i]
                            let df = mDF[ci]
                            let grayDelta: SIMD3<Float>
                            if let toneGray {
                                grayDelta = toneGray * (rgb * Rec2020.luma).sum() - rgb
                            } else {
                                grayDelta = SIMD3<Float>(repeating: (rgb * Rec2020.luma).sum()) - rgb
                            }
                            let rgbMax = rgb.max()
                            let endRGB = rgb + grayDelta
                            let endMax = endRGB.max()
                            let noGamutComp = rgbMax > 0 && rgb.min() > rgbMax * 0.125
                                && endMax > 0 && endRGB.min() > endMax * 0.125
                            var uCnt = 0
                            if noGamutComp {
                                let e0 = scaledMat * rgb
                                let eDelta = scaledMat * grayDelta
                                let luma0 = simd_dot(rgb, Rec2020.luma)
                                let lumaDelta = simd_dot(grayDelta, Rec2020.luma)
                                var lastT: Float = .nan
                                for level in 0..<levels {
                                    let a = row0[level]
                                    let adj = a + frac * (row1[level] - a)
                                    let t = adj.w * df
                                    if t != lastT {
                                        lastT = t
                                        let e = t == 0 ? e0 : (e0 + t * eDelta)
                                        let eb = max(0, luma0 + t * lumaDelta) * scaledLuma
                                        let s = layer.fastLinearRatioFromEB(e: e, eb: eb)
                                        let o = uCnt &* 3
                                        fbLogIn[o] = s.x; fbLogIn[o &+ 1] = s.y; fbLogIn[o &+ 2] = s.z
                                        uCnt &+= 1
                                    }
                                    fbIdx[level] = Int32(uCnt &- 1)
                                }
                            } else {
                                var lastScene = SIMD3<Float>(repeating: .nan)
                                for level in 0..<levels {
                                    let a = row0[level]
                                    let adj = a + frac * (row1[level] - a)
                                    let scene = adj.w == 0 ? rgb : rgb + (adj.w * df) * grayDelta
                                    if scene != lastScene {
                                        lastScene = scene
                                        let s = layer.fastLinearRatio(compressed: GamutCompression.compress(scene),
                                                                      scaledMatrix: scaledMat, lumaScale: scaledLuma)
                                        let o = uCnt &* 3
                                        fbLogIn[o] = s.x; fbLogIn[o &+ 1] = s.y; fbLogIn[o &+ 2] = s.z
                                        uCnt &+= 1
                                    }
                                    fbIdx[level] = Int32(uCnt &- 1)
                                }
                            }
                            var nFb = Int32(uCnt &* 3)
                            vvlog2f(fbLogOut, fbLogIn, &nFb)
                            for u in 0..<uCnt {
                                let o = u &* 3
                                fbDye[u] = tetCache.sampleFinite(SIMD3<Float>(fbLogOut[o], fbLogOut[o &+ 1], fbLogOut[o &+ 2]),
                                                                 from: negHalfSampler)
                            }
                            var level = 0
                            while level &+ 4 <= levels {
                                let a0 = row0[level]; let adj0 = a0 + frac * (row1[level] - a0)
                                let a1 = row0[level &+ 1]; let adj1 = a1 + frac * (row1[level &+ 1] - a1)
                                let a2 = row0[level &+ 2]; let adj2 = a2 + frac * (row1[level &+ 2] - a2)
                                let a3 = row0[level &+ 3]; let adj3 = a3 + frac * (row1[level &+ 3] - a3)
                                let d0 = fbDye[Int(fbIdx[level])]
                                let d1 = fbDye[Int(fbIdx[level &+ 1])]
                                let d2 = fbDye[Int(fbIdx[level &+ 2])]
                                let d3 = fbDye[Int(fbIdx[level &+ 3])]
                                if tonesIncludeOffset {
                                    evalPrintSoA4(
                                        SIMD4(d0.x + adj0.x, d1.x + adj1.x, d2.x + adj2.x, d3.x + adj3.x),
                                        SIMD4(d0.y + adj0.y, d1.y + adj1.y, d2.y + adj2.y, d3.y + adj3.y),
                                        SIMD4(d0.z + adj0.z, d1.z + adj1.z, d2.z + adj2.z, d3.z + adj3.z),
                                        level: level, w: w, dw: dw, vW: vW, vDW: vDW
                                    )
                                } else {
                                    let o0 = offPtr[level], o1 = offPtr[level &+ 1], o2 = offPtr[level &+ 2], o3 = offPtr[level &+ 3]
                                    evalPrintSoA4(
                                        SIMD4(d0.x + o0.x + adj0.x, d1.x + o1.x + adj1.x, d2.x + o2.x + adj2.x, d3.x + o3.x + adj3.x),
                                        SIMD4(d0.y + o0.y + adj0.y, d1.y + o1.y + adj1.y, d2.y + o2.y + adj2.y, d3.y + o3.y + adj3.y),
                                        SIMD4(d0.z + o0.z + adj0.z, d1.z + o1.z + adj1.z, d2.z + o2.z + adj2.z, d3.z + o3.z + adj3.z),
                                        level: level, w: w, dw: dw, vW: vW, vDW: vDW
                                    )
                                }
                                level &+= 4
                            }
                            while level < levels {
                                let a = row0[level]; let adj = a + frac * (row1[level] - a)
                                let d = fbDye[Int(fbIdx[level])]
                                let sumDye = tonesIncludeOffset
                                    ? (d + SIMD3<Float>(adj.x, adj.y, adj.z))
                                    : (d + offPtr[level] + SIMD3<Float>(adj.x, adj.y, adj.z))
                                evalPrint1(sumDye, level: level, w: w, dw: dw)
                                level &+= 1
                            }
                        }
                        chunkStart &+= chunkCount
                    }
                }

                let invTotal = 1.0 / total
                let lowL = Float(lPtr[0]) * invTotal
                let highL = Float(lPtr[levels &- 1]) * invTotal
                let lowC = cPtr[0] * invTotal
                let highC = cPtr[levels &- 1] * invTotal
                let lightness = [Float](unsafeUninitializedCapacity: totalLevels) { buf, initCount in
                    for i in 0..<prefix { buf[i] = lowL }
                    for i in 0..<levels { buf[prefix &+ i] = Float(lPtr[i]) * invTotal }
                    for i in (prefix &+ levels)..<totalLevels { buf[i] = highL }
                    initCount = totalLevels
                }
                let clipped = [Float](unsafeUninitializedCapacity: totalLevels) { buf, initCount in
                    for i in 0..<prefix { buf[i] = lowC }
                    for i in 0..<levels { buf[prefix &+ i] = cPtr[i] * invTotal }
                    for i in (prefix &+ levels)..<totalLevels { buf[i] = highC }
                    initCount = totalLevels
                }
                return (lightness, clipped)
            }
        }
    }
}

import Foundation

/// Each control is Lightroom's change of output lightness (`LightroomToneTargets`). The render's
/// neutral transfer T, the print's CIE L* for a neutral scene `x` stops from the manual reference
/// (through the Negative LUT at the rating, the print offset and the Print LUT), turns a lightness
/// change into a scene change: `g(x) = T⁻¹(target(T(x))) − x`. So the controls act on light before
/// the film, as Lightroom's act before its profile's curve, and land where their targets say on every
/// stock, rating and print exposure. The targets were fitted with Exposure at 0, where every read
/// agrees. With Exposure set, the global table reads `x` after it, and on 2026-11-06-1 the local table
/// reads the base before it, as Lightroom's Highlights and Shadows do.
/// - Lightness is the print's own: its black (T at the bottom of the Negative LUT's range) is 0
///   and its white (T at the top) is 100. Lightroom's L* runs from its output's black to its
///   white; a print's runs from about 4 to 99, and a target taken literally below the paper's
///   black could only be met by crushing the toe to it.
public struct ManualToneTables: Sendable, Equatable {
    public static let sampleCount = 512
    static let minimumSlope: Float = 1
    static let minimumTargetSlope: Float = 0.05
    static let gainKnee: Float = 2
    static let gainLimit: Float = 4

    public let start: Float
    public let step: Float
    public let global: [Float]
    public let local: [Float]
    public let globalActive: Bool
    public let localActive: Bool
    let transfer: [Float]
    let regularized: [Float]

    public func value(_ table: [Float], at x: Float) -> Float {
        let last = Float(table.count - 1)
        let scaled = (x - start) * (1 / step)
        let position = scaled.isNaN ? 0 : min(max(scaled, 0), last)
        let low = min(Int(position), table.count - 2)
        let a = table[low], b = table[low + 1]
        return a + (b - a) * (position - Float(low))
    }

    var maximumGain: Float { max(0, global.max() ?? 0) + max(0, local.max() ?? 0) }

    init(adjustments a: ManualAdjustments, referenceStops: Float, stock: Stock, settings: DevelopSettings) {
        let neutral = Transfer(referenceStops: referenceStops, stock: stock, settings: settings)
        start = neutral.start
        step = neutral.step
        transfer = neutral.lightness
        regularized = neutral.regularized

        let globalTargets = [Target(LightroomToneTargets.whites, value: a.whites),
                             Target(LightroomToneTargets.blacks, value: a.blacks),
                             Target(LightroomToneTargets.contrast, value: a.contrast)].compactMap { $0 }
        let localTargets = [Target(LightroomToneTargets.highlights, value: a.highlights),
                            Target(LightroomToneTargets.shadows, value: a.shadows)].compactMap { $0 }
        globalActive = !globalTargets.isEmpty
        localActive = !localTargets.isEmpty
        global = Self.gains(composing: globalTargets, regularized: regularized, xs: neutral.xs, step: step)
        local = Self.gains(composing: localTargets, regularized: regularized, xs: neutral.xs, step: step)
    }

    struct Transfer: Sendable, Equatable {
        let start: Float
        let step: Float
        let xs: [Float]
        let lightness: [Float]
        let regularized: [Float]

        init(referenceStops: Float, stock: Stock, settings: DevelopSettings) {
            let stock = (try? stock.resolved(processID: settings.processID, printMediumID: settings.printMediumID)) ?? stock
            let count = ManualToneTables.sampleCount
            let encoding = stock.negative.encoding
            let rated = settings.exposureStops(boxSpeed: stock.boxSpeed)
            let offset = settings.printOffset(for: stock)
            let shift = referenceStops - rated - log2(0.18 / encoding.midGray)
            let start = -encoding.stopsBelowMidGray + shift - ManualToneTables.gainLimit
            let step = (encoding.range + 2 * ManualToneTables.gainLimit) / Float(count - 1)
            let xs = [Float](unsafeUninitializedCapacity: count) { buf, initialized in
                for i in 0..<count { buf[i] = start + Float(i) * step }
                initialized = count
            }
            self.start = start
            self.step = step
            self.xs = xs

            let isLayerLog = stock.negativeCoordinateSpace == .layerLog
            let layerExposure = isLayerLog ? LayerExposureFast(stock: stock, illuminantID: settings.captureIlluminantID) : nil
            let ratedGain = exp2(rated)
            let isMonochrome = stock.monochrome != nil
            let silverPaper = stock.silverPaper
            let densityRange = stock.densityRange
            let grade = settings.paperGrade
            let gradeContrast = grade.contrast
            let encBelow = encoding.stopsBelowMidGray
            let encRange = encoding.range

            let transfer = [Float](unsafeUninitializedCapacity: count) { buf, initialized in
                xs.withUnsafeBufferPointer { xsBuf in
                    let xsPtr = xsBuf.baseAddress!
                    stock.negative.withSampler { negSampler in
                        stock.print.withSampler { printSampler in
                            for i in 0..<count {
                                let x = xsPtr[i]
                                let negative: SIMD3<Float>
                                if let layerExposure {
                                    let scene = SIMD3<Float>(repeating: 0.18 * exp2(x - referenceStops))
                                    let exposed = GamutCompression.compress(scene) * ratedGain
                                    negative = negSampler.storedSample(layerExposure.address(exposed: exposed))
                                } else {
                                    let encoded = min(max((x - shift + encBelow) / encRange, 0), 1)
                                    negative = negSampler.sample(encoded: SIMD3(repeating: encoded))
                                }
                                let printRGB: SIMD3<Float>
                                if let paper = silverPaper {
                                    let amount = (negative + offset).x
                                    printRGB = SIMD3(repeating: paper.light(amount: amount, range: densityRange, grade: grade))
                                } else {
                                    let raw = negative + offset
                                    let adjusted = isMonochrome ? SIMD3(repeating: 0.5 + (raw.x - 0.5) * gradeContrast) : raw
                                    let density = LUT3D.clamp(adjusted, .zero, SIMD3(repeating: 1))
                                    printRGB = printSampler.sample(encoded: density)
                                }
                                buf[i] = ManualToneTables.lightness(ManualRenderSettings.luminance(printRGB))
                            }
                        }
                    }
                }
                initialized = count
            }
            lightness = transfer
            let black = transfer[0], span = max(transfer[count - 1] - black, 1)
            let least = ManualToneTables.minimumSlope * step
            self.regularized = [Float](unsafeUninitializedCapacity: count) { reg, initialized in
                transfer.withUnsafeBufferPointer { tBuf in
                    let tPtr = tBuf.baseAddress!
                    for i in 0..<count {
                        reg[i] = 100 * (tPtr[i] - black) / span
                    }
                }
                var anchor = 0
                var bestRise = -Float.infinity
                for i in 0..<(count - 1) {
                    let rise = reg[i &+ 1] - reg[i]
                    if rise > bestRise {
                        bestRise = rise
                        anchor = i
                    }
                }
                var prevOwn = reg[anchor]
                var i = anchor + 1
                while i < count {
                    let curOwn = reg[i]
                    let rise = curOwn - prevOwn
                    prevOwn = curOwn
                    reg[i] = reg[i &- 1] + max(rise, least)
                    i &+= 1
                }
                prevOwn = reg[anchor]
                i = anchor - 1
                while i >= 0 {
                    let curOwn = reg[i]
                    let rise = prevOwn - curOwn
                    prevOwn = curOwn
                    reg[i] = reg[i &+ 1] - max(rise, least)
                    i &-= 1
                }
                initialized = count
            }
        }
    }

    static func gains(composing targets: [Target], regularized: [Float], xs: [Float], step: Float) -> [Float] {
        let count = xs.count
        guard !targets.isEmpty else { return [Float](repeating: 0, count: count) }
        return [Float](unsafeUninitializedCapacity: count) { out, initialized in
            regularized.withUnsafeBufferPointer { regBuf in
                xs.withUnsafeBufferPointer { xsBuf in
                    let t = regBuf.baseAddress!
                    let xPtr = xsBuf.baseAddress!
                    let last = count - 1
                    let t0 = t[0], tLast = t[last]
                    let start = xPtr[0]
                    var previous = -Float.infinity
                    var low = 0
                    for i in 0..<count {
                        let regI = t[i]
                        var aim = regI
                        for target in targets { aim += target.change(at: aim) }
                        if i > 0 { aim = max(aim, previous + minimumTargetSlope * (regI - t[i &- 1])) }
                        previous = aim
                        let inv: Float
                        if aim <= t0 {
                            inv = start + (aim - t0) / minimumSlope
                        } else if aim >= tLast {
                            inv = start + Float(last) * step + (aim - tLast) / minimumSlope
                        } else {
                            while low < last &- 1 && t[low &+ 1] <= aim { low &+= 1 }
                            inv = start + (Float(low) + (aim - t[low]) / (t[low &+ 1] - t[low])) * step
                        }
                        out[i] = limited(inv - xPtr[i])
                    }
                }
            }
            initialized = count
        }
    }

    static func writeGains(target: Target, scale: Float, regularized: UnsafeBufferPointer<Float>,
                           xs: UnsafeBufferPointer<Float>, step: Float,
                           into destination: UnsafeMutablePointer<Float>) {
        let count = xs.count
        let t = regularized.baseAddress!
        let xPtr = xs.baseAddress!
        let last = count - 1
        let t0 = t[0], tLast = t[last]
        let start = xPtr[0]
        var previous = -Float.infinity
        var low = 0
        var knot = 0
        for i in 0..<count {
            let regI = t[i]
            var aim = regI + target.changeMonotone(at: regI, cursor: &knot)
            if i > 0 { aim = max(aim, previous + minimumTargetSlope * (regI - t[i &- 1])) }
            previous = aim
            let inv: Float
            if aim <= t0 {
                inv = start + (aim - t0) / minimumSlope
            } else if aim >= tLast {
                inv = start + Float(last) * step + (aim - tLast) / minimumSlope
            } else {
                while low < last &- 1 && t[low &+ 1] <= aim { low &+= 1 }
                inv = start + (Float(low) + (aim - t[low]) / (t[low &+ 1] - t[low])) * step
            }
            let g = limited(inv - xPtr[i])
            destination[i] = scale == 1 ? g : g * scale
        }
    }

    static func inverse(_ lightness: Float, regularized t: [Float], start: Float, step: Float) -> Float {
        let last = t.count - 1
        if lightness <= t[0] { return start + (lightness - t[0]) / minimumSlope }
        if lightness >= t[last] { return start + Float(last) * step + (lightness - t[last]) / minimumSlope }
        var low = 0, high = last
        while high - low > 1 {
            let middle = (low + high) / 2
            if t[middle] <= lightness { low = middle } else { high = middle }
        }
        return start + (Float(low) + (lightness - t[low]) / (t[low + 1] - t[low])) * step
    }

    @inline(__always)
    static func limited(_ gain: Float) -> Float {
        let size = abs(gain)
        guard size > gainKnee else { return gain }
        let room = gainLimit - gainKnee
        return (gain < 0 ? -1 : 1) * (gainKnee + room * tanh((size - gainKnee) / room))
    }

    @inline(__always)
    static func lightness(_ y: Float) -> Float {
        y <= 216 / 24389 ? y * 24389 / 27 : 116 * cbrt(y) - 16
    }

    struct Target {
        let lightness: [Float]
        let change: [Float]
        let tangents: [Float]

        init?(_ rows: [[Float]], value: Float, values rowValues: [Float] = LightroomToneTargets.values,
              lightness grid: [Float] = LightroomToneTargets.lightness) {
            guard value != 0 else { return nil }
            let gridCount = grid.count
            let totalValues = rowValues.count + 1
            let zeroIdx = rowValues.firstIndex { $0 > 0 } ?? rowValues.count
            @inline(__always)
            func valueAt(_ idx: Int) -> Float {
                if idx < zeroIdx { return rowValues[idx] }
                if idx == zeroIdx { return 0 }
                return rowValues[idx &- 1]
            }
            let minVal = valueAt(0)
            let maxVal = valueAt(totalValues - 1)
            let clamped = min(max(value, minVal), maxVal)
            var upper = totalValues - 1
            for idx in 0..<totalValues where valueAt(idx) >= clamped {
                upper = idx
                break
            }
            upper = max(1, min(totalValues - 1, upper))
            let lowVal = valueAt(upper - 1)
            let highVal = valueAt(upper)
            let t = (clamped - lowVal) / (highVal - lowVal)
            lightness = grid
            let lowRow: [Float]? = (upper - 1 == zeroIdx) ? nil : rows[upper - 1 < zeroIdx ? upper - 1 : upper - 2]
            let highRow: [Float]? = (upper == zeroIdx) ? nil : rows[upper < zeroIdx ? upper : upper - 1]
            let ch = [Float](unsafeUninitializedCapacity: gridCount) { buf, initialized in
                for k in 0..<gridCount {
                    let a = lowRow?[k] ?? 0
                    let b = highRow?[k] ?? 0
                    buf[k] = a + (b - a) * t
                }
                initialized = gridCount
            }
            change = ch
            tangents = Self.tangents(x: lightness, y: ch)
        }

        @inline(__always)
        func change(at l: Float) -> Float {
            let last = lightness.count - 1
            if l <= lightness[0] { return change[0] }
            if l >= lightness[last] { return change[last] }
            var i = 0
            while i < last - 1 && l > lightness[i + 1] { i += 1 }
            let h = lightness[i + 1] - lightness[i], u = (l - lightness[i]) / h
            let u2 = u * u, u3 = u2 * u
            return (2 * u3 - 3 * u2 + 1) * change[i] + (u3 - 2 * u2 + u) * h * tangents[i]
                + (-2 * u3 + 3 * u2) * change[i + 1] + (u3 - u2) * h * tangents[i + 1]
        }

        @inline(__always)
        func changeMonotone(at l: Float, cursor i: inout Int) -> Float {
            let last = lightness.count - 1
            if l <= lightness[0] { return change[0] }
            if l >= lightness[last] { return change[last] }
            while i < last &- 1 && l > lightness[i &+ 1] { i &+= 1 }
            let h = lightness[i &+ 1] - lightness[i], u = (l - lightness[i]) / h
            let u2 = u * u, u3 = u2 * u
            return (2 * u3 - 3 * u2 + 1) * change[i] + (u3 - 2 * u2 + u) * h * tangents[i]
                + (-2 * u3 + 3 * u2) * change[i &+ 1] + (u3 - u2) * h * tangents[i &+ 1]
        }

        private static func tangents(x: [Float], y: [Float]) -> [Float] {
            let n = x.count
            let slopeCount = n - 1
            var slopes = [Float](repeating: 0, count: slopeCount)
            for i in 0..<slopeCount { slopes[i] = (y[i + 1] - y[i]) / (x[i + 1] - x[i]) }
            var tangents = [Float](repeating: 0, count: n)
            tangents[0] = slopes[0]; tangents[n - 1] = slopes[slopeCount - 1]
            for i in 1..<(n - 1) where slopes[i - 1] * slopes[i] > 0 {
                let h0 = x[i] - x[i - 1], h1 = x[i + 1] - x[i]
                let w0 = 2 * h1 + h0, w1 = h1 + 2 * h0
                tangents[i] = (w0 + w1) / (w0 / slopes[i - 1] + w1 / slopes[i])
            }
            for i in 0..<slopeCount {
                if slopes[i] == 0 { tangents[i] = 0; tangents[i + 1] = 0; continue }
                let a = tangents[i] / slopes[i], b = tangents[i + 1] / slopes[i], length = a * a + b * b
                if length > 9 {
                    let scale = 3 / sqrt(length)
                    tangents[i] = scale * a * slopes[i]; tangents[i + 1] = scale * b * slopes[i]
                }
            }
            return tangents
        }
    }
}

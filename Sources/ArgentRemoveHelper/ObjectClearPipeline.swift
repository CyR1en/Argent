import Accelerate
import ArgentCore
import Foundation

enum ObjectClear {
    /// `vae/config.json`'s scaling factor.
    static let scaling: Float = 0.13025
    static let fuseIndex = 5
    static let tokens = 77
    static let stateWidth = 2048
    static let pooledWidth = 1280
    static let objectSide = 224
    static let latentScale = 8
    static let sides = RemovalPatch.leastWorkingSide...RemovalPatch.longSideLimit

    @inline(__always) static func half(_ x: Float) -> Float { Float(Float16(x)) }

    static func half(_ values: [Float]) -> [Float] { each(values) { half($0) } }

    /// `value` of every float by itself, in a loop the compiler can run several at a time, as it cannot run `map`.
    @inline(__always) static func each(_ a: [Float], _ value: (Float) -> Float) -> [Float] {
        a.withUnsafeBufferPointer { a in
            [Float](unsafeUninitializedCapacity: a.count) { out, count in
                for i in 0..<a.count { out[i] = value(a[i]) }
                count = a.count
            }
        }
    }

    @inline(__always) static func each(_ a: [Float], _ b: [Float], _ value: (Float, Float) -> Float) -> [Float] {
        let shared = min(a.count, b.count)
        return a.withUnsafeBufferPointer { a in
            b.withUnsafeBufferPointer { b in
                [Float](unsafeUninitializedCapacity: shared) { out, count in
                    for i in 0..<shared { out[i] = value(a[i], b[i]) }
                    count = shared
                }
            }
        }
    }

    static func pictureTensor(_ rgb: [UInt8], width: Int, height: Int) -> [Float] {
        let plane = width * height
        precondition(rgb.count == 3 * plane)
        return rgb.withUnsafeBufferPointer { rgb in
            [Float](unsafeUninitializedCapacity: 3 * plane) { out, count in
                for c in 0..<3 {
                    let to = out.baseAddress! + c * plane
                    vDSP_vfltu8(rgb.baseAddress! + c, 3, to, 1, vDSP_Length(plane))
                    for p in 0..<plane { to[p] = to[p] / 255 * 2 - 1 }
                }
                count = 3 * plane
            }
        }
    }

    static func maskTensor(_ gray: [UInt8]) -> [Float] {
        // 128 is the first byte whose 255th is half or more.
        gray.withUnsafeBufferPointer { gray in
            [Float](unsafeUninitializedCapacity: gray.count) { out, count in
                for p in 0..<gray.count { out[p] = gray[p] >= 128 ? 1 : 0 }
                count = gray.count
            }
        }
    }

    static func objectAlone(_ picture: [Float], mask: [Float]) -> [Float] {
        let plane = mask.count
        precondition(picture.count == 3 * plane)
        return picture.withUnsafeBufferPointer { picture in
            mask.withUnsafeBufferPointer { mask in
                [Float](unsafeUninitializedCapacity: 3 * plane) { out, count in
                    for c in 0..<3 {
                        let from = picture.baseAddress! + c * plane, to = out.baseAddress! + c * plane
                        for p in 0..<plane { to[p] = from[p] * (mask[p] > 0.5 ? 1 : 0) }
                    }
                    count = 3 * plane
                }
            }
        }
    }

    /// `mask_latents`: the mask's every eighth pixel from (0, 0), as F.interpolate's nearest does.
    static func maskLatents(_ mask: [Float], width: Int, height: Int) -> [Float] {
        let w = width / latentScale, h = height / latentScale
        var out = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w { out[y * w + x] = mask[(y * latentScale) * width + x * latentScale] }
        }
        return out
    }

    private static func antialiasWeights(from sizeIn: Int, to sizeOut: Int) -> [(first: Int, weights: [Double])] {
        let scale = Double(sizeIn) / Double(sizeOut), support = max(scale, 1)
        return (0..<sizeOut).map { i in
            let center = scale * (Double(i) + 0.5)
            let lo = max(Int(center - support + 0.5), 0), hi = min(Int(center + support + 0.5), sizeIn)
            var weights = (0..<(hi - lo)).map { j in max(0, 1 - abs((Double(j + lo) - center + 0.5) / support)) }
            let sum = numpySum(weights)
            weights = weights.map { $0 / sum }
            return (lo, weights)
        }
    }

    static func resizeAntialias(_ x: [Float], channels: Int, width: Int, height: Int, side: Int = objectSide) -> [Float] {
        precondition(x.count == channels * width * height)
        let columns = antialiasWeights(from: width, to: side), rows = antialiasWeights(from: height, to: side)
        return x.withUnsafeBufferPointer { x in
            withUnsafeTemporaryAllocation(of: Double.self, capacity: (channels * height + 1) * side) { room in
                let across = room.baseAddress!, total = across + channels * height * side
                for (i, column) in columns.enumerated() {
                    column.weights.withUnsafeBufferPointer { weights in
                        for y in 0..<(channels * height) {
                            let from = x.baseAddress! + y * width + column.first
                            var sum = 0.0
                            for k in 0..<weights.count { sum += Double(from[k]) * weights[k] }
                            across[y * side + i] = sum
                        }
                    }
                }
                return [Float](unsafeUninitializedCapacity: channels * side * side) { out, count in
                    for c in 0..<channels {
                        for (j, row) in rows.enumerated() {
                            // Weight by weight over a whole row: each value's terms are still added in their order.
                            total.update(repeating: 0, count: side)
                            for (k, weight) in row.weights.enumerated() {
                                let from = across + (c * height + row.first + k) * side
                                for i in 0..<side { total[i] += from[i] * weight }
                            }
                            for i in 0..<side { out[(c * side + j) * side + i] = Float(total[i]) }
                        }
                    }
                    count = channels * side * side
                }
            }
        }
    }

    /// NumPy's sum of a short row of doubles, so a weight divided by it is the reference's to the last bit: pairwise, by eight
    /// running sums when there are eight or more.
    static func numpySum(_ values: [Double]) -> Double {
        guard values.count >= 8 else { return values.reduce(0, +) }
        var r = Array(values[0..<8])
        var i = 8
        while i + 8 <= values.count {
            for k in 0..<8 { r[k] += values[i + k] }
            i += 8
        }
        var sum = ((r[0] + r[1]) + (r[2] + r[3])) + ((r[4] + r[5]) + (r[6] + r[7]))
        while i < values.count { sum += values[i]; i += 1 }
        return sum
    }

    static func fusePrompt(_ states: [Float], row: [Float]) -> [Float] {
        var out = states
        out.replaceSubrange((fuseIndex * stateWidth)..<((fuseIndex + 1) * stateWidth), with: row)
        return out
    }

    static func sampleLatents(moments: [Float], noise: [Float]) -> [Float] {
        let count = noise.count
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let mean = moments[i], logvar = min(max(moments[count + i], -30), 20)
            out[i] = half(half(mean + half(Foundation.exp(0.5 * logvar)) * noise[i]) * scaling)
        }
        return out
    }

    static func initialLatents(noise: [Float], factor: Float) -> [Float] {
        each(noise) { half($0 * factor) }
    }

    static func unetSample(latents: [Float], sigma: Float, maskLatents: [Float], maskedPictureLatents: [Float]) -> [Float] {
        let divisor = Foundation.pow(sigma * sigma + 1, 0.5)
        return each(latents) { half($0 / divisor) } + maskLatents + maskedPictureLatents
    }

    static func guide(unconditional: [Float], conditional: [Float], guidance: Float) -> [Float] {
        each(unconditional, conditional) { u, c in half(u + half(guidance * half(c - u))) }
    }

    /// `euler_step`: `x + eps * (sigma_next - sigma)` as the scheduler computes it, `sigma * eps` in half and the rest in floats.
    static func eulerStep(latents: [Float], noise: [Float], sigma: Float, next: Float) -> [Float] {
        let delta = next - sigma
        return each(latents, noise) { x, eps in
            let denoised = x - half(sigma * eps)
            return half(x + (x - denoised) / sigma * delta)
        }
    }

    static func afterFirstStep(_ stepped: [Float], pictureLatents: [Float], noise: [Float], nextSigma: Float, maskLatents: [Float]) -> [Float] {
        let plane = maskLatents.count, sigma = half(nextSigma)
        return (0..<stepped.count).map { i in
            let noised = half(pictureLatents[i] + half(noise[i] * sigma))
            let m = maskLatents[i % plane]
            return half(half((1 - m) * noised) + half(m * stepped[i]))
        }
    }

    static func decoderLatents(_ latents: [Float]) -> [Float] { each(latents) { half($0 / scaling) } }

    static func attentionBytes(_ reduced: [Float], latentWidth w: Int, latentHeight h: Int) -> [UInt8]? {
        let up = upsampleBilinear2x(half(reduced), width: w / 2, height: h / 2).map(half)
        guard let lo = up.min(), let hi = up.max(), hi > lo, lo.isFinite, hi.isFinite else { return nil }
        let range = hi - lo
        return up.map { value in
            let stretched = half((value - lo) / range)
            return UInt8(half(stretched * 255))
        }
    }

    /// `_upsample_bilinear_2x`: F.interpolate at scale 2, bilinear, `align_corners` false.
    static func upsampleBilinear2x(_ x: [Float], width: Int, height: Int) -> [Float] {
        func axis(_ n: Int) -> [(Int, Int, Float)] {
            (0..<(2 * n)).map { i in
                let source = max((Double(i) + 0.5) / 2 - 0.5, 0)
                let i0 = Int(source.rounded(.down))
                return (i0, min(i0 + 1, n - 1), Float(source - Double(i0)))
            }
        }
        let rows = axis(height), columns = axis(width)
        var top = [Float](repeating: 0, count: 2 * height * width)
        for (r, (r0, r1, t)) in rows.enumerated() {
            for c in 0..<width { top[r * width + c] = x[r0 * width + c] * (1 - t) + x[r1 * width + c] * t }
        }
        var out = [Float](repeating: 0, count: 4 * height * width)
        for r in 0..<(2 * height) {
            for (c, (c0, c1, t)) in columns.enumerated() {
                out[r * 2 * width + c] = top[r * width + c0] * (1 - t) + top[r * width + c1] * t
            }
        }
        return out
    }

    static func pictureBytes(_ decoded: [Float], width: Int, height: Int) -> [UInt8] {
        let plane = width * height
        precondition(decoded.count == 3 * plane)
        var out = [UInt8](repeating: 0, count: 3 * plane)
        out.withUnsafeMutableBufferPointer { out in
            decoded.withUnsafeBufferPointer { decoded in
                withUnsafeTemporaryAllocation(of: Float.self, capacity: plane) { values in
                    let values = values.baseAddress!
                    for c in 0..<3 {
                        let from = decoded.baseAddress! + c * plane
                        for p in 0..<plane {
                            let unit = min(max(half(half(from[p] / 2) + 0.5), 0), 1)
                            values[p] = (unit * 255).rounded(.toNearestOrEven)
                        }
                        vDSP_vfixu8(values, 1, out.baseAddress! + c, 3, vDSP_Length(plane))
                    }
                }
            }
        }
        return out
    }
}

/// The Euler scheduler as the pipeline configures it (`schedule`): `scaled_linear` betas 0.00085 to 0.012 over 1000 steps,
/// "leading" spacing with an offset of 1.
struct EulerSchedule: Equatable {
    let timesteps: [Float]
    let sigmas: [Float]
    let initialFactor: Float

    init(timesteps: [Float], sigmas: [Float], initialFactor: Float) {
        self.timesteps = timesteps; self.sigmas = sigmas; self.initialFactor = initialFactor
    }

    init(steps: Int) {
        // torch.linspace in floats: from the start up to the middle, from the end down after it.
        let lo = Float(Foundation.pow(0.00085, 0.5)), hi = Float(Foundation.pow(0.012, 0.5))
        let step = (hi - lo) / Float(999)
        var cumulative: Float = 1
        var all = [Float](repeating: 0, count: 1000)
        for i in 0..<1000 {
            let n = Float(i)
            let root = i < 500 ? lo + step * n : hi - step * (Float(999) - n)
            let beta = root * root
            cumulative *= 1 - beta
            all[i] = ((1 - cumulative) / cumulative).squareRoot()
        }
        let spacing = 1000 / steps
        timesteps = (0..<steps).reversed().map { Float($0 * spacing + 1) }
        // The timesteps are whole numbers, where np.interp reads the table exactly.
        sigmas = timesteps.map { all[Int($0)] } + [0]
        initialFactor = Foundation.pow(sigmas[0] * sigmas[0] + 1, 0.5)
    }
}

struct NoiseDraws {
    private var state: (UInt64, UInt64, UInt64, UInt64)

    init(seed: UInt64) {
        var mixer = seed
        func next() -> UInt64 {
            mixer &+= 0x9E37_79B9_7F4A_7C15
            var z = mixer
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        state = (next(), next(), next(), next())
    }

    private mutating func next() -> UInt64 {
        let result = ((state.1 &* 5) << 7 | (state.1 &* 5) >> 57) &* 9
        let t = state.1 << 17
        state.2 ^= state.0
        state.3 ^= state.1
        state.1 ^= state.2
        state.0 ^= state.3
        state.2 ^= t
        state.3 = state.3 << 45 | state.3 >> 19
        return result
    }

    mutating func normal(_ count: Int) -> [Float] {
        var out = [Float]()
        out.reserveCapacity(count + 1)
        while out.count < count {
            let u1 = (Double(next() >> 11) + 1) / 9_007_199_254_740_992
            let u2 = Double(next() >> 11) / 9_007_199_254_740_992
            let radius = (-2 * Foundation.log(u1)).squareRoot(), angle = 2 * Double.pi * u2
            out.append(ObjectClear.half(Float(radius * Foundation.cos(angle))))
            out.append(ObjectClear.half(Float(radius * Foundation.sin(angle))))
        }
        return Array(out.prefix(count))
    }
}

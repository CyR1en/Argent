import Foundation

public struct GrainTable: Sendable, Equatable {
    public let amounts: [[Float]]
    public let sigma48: [[Float]]

    public init(amounts: [[Float]], sigma48: [[Float]]) {
        self.amounts = amounts
        self.sigma48 = sigma48
    }

    public func sigma(layer: Int, amount: Float) -> Float {
        var upper = 1
        return sigma(layer: layer, amount: amount, upper: &upper)
    }

    private func sigma(layer: Int, amount: Float, upper: inout Int) -> Float {
        guard let first = amounts.first, let last = amounts.last else { return 0 }
        if amount <= first[layer] { return sigma48[0][layer] }
        if amount >= last[layer] { return sigma48[sigma48.count - 1][layer] }
        while upper < amounts.count - 1, amounts[upper][layer] < amount { upper += 1 }
        let a0 = amounts[upper - 1][layer], a1 = amounts[upper][layer]
        let t = a1 > a0 ? (amount - a0) / (a1 - a0) : 0
        return sigma48[upper - 1][layer] + t * (sigma48[upper][layer] - sigma48[upper - 1][layer])
    }

    public func sampled(count: Int = 256) -> [SIMD3<Float>] {
        var red = 1, green = 1, blue = 1
        return (0..<count).map { index in
            let amount = Float(index) / Float(count - 1)
            return SIMD3(sigma(layer: 0, amount: amount, upper: &red),
                         sigma(layer: 1, amount: amount, upper: &green),
                         sigma(layer: 2, amount: amount, upper: &blue))
        }
    }
}

public enum GrainModel {
    public static let filmLongEdgeMicrometres: Float = 36_000

    public static let pitchRatios: [(pitch: Float, ratio: Float)] = [
        (5.137, 4.02), (10.27, 2.95), (17.58, 2.07), (20.55, 1.84), (41.1, 1.02),
    ]

    private static let cloudDiametersMicrometres: [Float] = [6.5, 15]

    public static let cloudSigmasMicrometres: [Float] = cloudDiametersMicrometres.map { $0 * 0.3216 }

    public static let amount: Float = 1.0

    public static func pitchMicrometres(longSide: Int) -> Float { filmLongEdgeMicrometres / Float(max(longSide, 1)) }

    public static func pixelRatio(longSide: Int) -> Float {
        let pitch = log(pitchMicrometres(longSide: longSide))
        let points = pitchRatios.map { (log($0.pitch), log($0.ratio)) }
        var lower = 0
        while lower < points.count - 2, pitch > points[lower + 1].0 { lower += 1 }
        let (x0, y0) = points[lower], (x1, y1) = points[lower + 1]
        return exp(y0 + (pitch - x0) * (y1 - y0) / (x1 - x0))
    }

    public static func developLongSide(longSide: Int, scale: Float) -> Int {
        guard scale > 0, scale < 1,
              let develop = Int(exactly: (Float(longSide) / scale).rounded()) else { return longSide }
        return max(longSide, develop)
    }

    public static func resized(kernels: [[Float]], from: Int, to: Int) -> (kernels: [[Float]], sigma: Float) {
        let autocorrelations = kernels.map { resizedAutocorrelation($0, from: from, to: to) }
        let tile = kernels.reduce(0.0) { total, kernel in
            let squares = kernel.reduce(0.0) { $0 + Double($1) * Double($1) }
            return total + squares * squares
        }
        let resized = autocorrelations.reduce(0.0) { $0 + $1[0] * $1[0] }
        return (autocorrelations.map { spectralRoot($0, radius: $0.count) }, Float((resized / tile).squareRoot()))
    }

    static func resizedAutocorrelation(_ kernel: [Float], from: Int, to: Int) -> [Double] {
        let radius = kernel.count / 2
        let own = (0...(2 * radius)).map { lag in
            (0..<(kernel.count - lag)).reduce(0.0) { $0 + Double(kernel[$1]) * Double(kernel[$1 + lag]) }
        }
        var (a, b) = (from, to)
        while b != 0 { (a, b) = (b, a % b) }
        let sources = from / a, outputs = to / a
        let weights: [[Double]] = (0..<outputs).map { j in
            let x0 = j * sources, x1 = x0 + sources
            return (x0 / outputs..<min((x1 + outputs - 1) / outputs, sources)).map { x in
                Double(min((x + 1) * outputs, x1) - max(x * outputs, x0)) / Double(sources)
            }
        }
        let lags = Int((Double(2 * radius + 2) * Double(to) / Double(from)).rounded(.up)) + 1
        return (0...lags).map { lag in
            var total = 0.0
            for j in 0..<outputs {
                let right = weights[(j + lag) % outputs]
                let offset = (j + lag) * sources / outputs - j * sources / outputs
                for (x, wx) in weights[j].enumerated() {
                    let center = x - offset
                    let lo = max(0, center - 2 * radius), hi = min(right.count, center + 2 * radius + 1)
                    guard lo < hi else { continue }
                    for y in lo..<hi { total += wx * right[y] * own[abs(center - y)] }
                }
            }
            return total / Double(outputs)
        }
    }

    static func spectralRoot(_ autocorrelation: [Double], radius: Int) -> [Float] {
        let count = 1024
        let frequencies = (0..<count).map { (Double($0) + 0.5) / Double(2 * count) }
        let amplitudes = frequencies.map { nu -> Double in
            var power = autocorrelation[0]
            for lag in 1..<autocorrelation.count { power += 2 * autocorrelation[lag] * cos(2 * .pi * nu * Double(lag)) }
            return max(power, 0).squareRoot()
        }
        let half = (0...radius).map { tap in
            zip(frequencies, amplitudes).reduce(0.0) { $0 + $1.1 * cos(2 * .pi * $1.0 * Double(tap)) } / Double(count)
        }
        return (half.reversed() + half.dropFirst()).map { Float($0) }
    }

    public static func seed(name: String, captureDate: Date?) -> UInt32 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        let key = name + "|" + (captureDate.map { String(Int(($0.timeIntervalSince1970 * 1000).rounded())) } ?? "")
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return UInt32(truncatingIfNeeded: hash ^ (hash >> 32))
    }
}

extension GrainModel {
    static func diskVariance(diameter: Double) -> Double {
        let k = 4.082*diameter*diameter, n = 1024
        let step = 6.0/Double(n)
        var total = 0.0
        for i in 1...n {
            let u = Double(i)*step, x = .pi*48*u/sqrt(k)
            let aperture = 2*j1(x)/x
            total += Double(i == n ? 1 : i.isMultiple(of: 2) ? 2 : 4)*u*exp(-u*u)*aperture*aperture
        }
        return 2 * .pi/k * step/3 * total
    }

    private static let cloudVariances = Dictionary(uniqueKeysWithValues: cloudDiametersMicrometres.map {
        (Double($0), diskVariance(diameter: Double($0)))
    })

    static func apertureRatio(diameter: Double, pitch: Double) -> Double {
        let k = 4.082*diameter*diameter, t = .pi*pitch/sqrt(k)
        let factor = t < 1e-3 ? 1-t*t/6+pow(t,4)/30
            : sqrt(.pi)*erf(t)/t + expm1(-t*t)/(t*t)
        let variance = cloudVariances[diameter] ?? diskVariance(diameter: diameter)
        return sqrt(.pi/k/variance)*factor
    }
}

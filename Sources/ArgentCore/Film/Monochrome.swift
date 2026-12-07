import Foundation
import Metal

public enum MonochromeFilter: String, CaseIterable, Codable, Sendable {
    case none, yellow, orange, red

    fileprivate var transmission: [SIMD3<Float>] {
        switch self {
        case .none: return Array(repeating: SIMD3(repeating: 1), count: 3)
        case .yellow: return [SIMD3(0.898, 0.903, 0.907), SIMD3(0.780, 0.884, 0.895), SIMD3(0, 0.055, 0.410)]
        case .orange: return [SIMD3(0.873, 0.887, 0.895), SIMD3(0, 0.290, 0.854), .zero]
        case .red: return [SIMD3(0.126, 0.750, 0.855), .zero, .zero]
        }
    }
}

public enum PaperGrade: Int, CaseIterable, Codable, Sendable {
    case doubleZero = -1, soft = 0, mediumSoft, normal, mediumHard, hard, extraHard

    public var title: String {
        switch self {
        case .doubleZero: return "00 · Extra soft"
        case .soft: return "0 · Soft"
        case .mediumSoft: return "1 · Medium soft"
        case .normal: return "2 · Normal"
        case .mediumHard: return "3 · Medium hard"
        case .hard: return "4 · Hard"
        case .extraHard: return "5 · Extra hard"
        }
    }

    var contrast: Float {
        switch self {
        case .doubleZero: return 90 / 160
        case .soft: return 90 / 130
        case .mediumSoft: return 90 / 110
        case .normal: return 1
        case .mediumHard: return 90 / 70
        case .hard: return 90 / 60
        case .extraHard: return 90 / 50
        }
    }
}

/// One silver image, represented as equal channels at the boundary of the shared print graph.
public enum MonochromeFilm: String, Sendable, CaseIterable, Codable {
    case triX, hp5

    private var sensitivity: [SIMD3<Float>] {
        switch self {
        case .triX:
            // F-4017 at net density 1.0, in log units relative to the highest sample.
            return [SIMD3(-0.27, -0.29, -0.31), SIMD3(-0.41, -0.26, -0.24), SIMD3(0, -0.15, -0.32)]
                .map { SIMD3(pow(10, $0.x), pow(10, $0.y), pow(10, $0.z)) }
        case .hp5:
            return [SIMD3(0.92, 0.92, 0.87), SIMD3(0.80, 0.93, 0.98), SIMD3(0.83, 0.82, 0.79)]
        }
    }

    public func weights(for filter: MonochromeFilter) -> SIMD3<Float> {
        let bands = zip(sensitivity, filter.transmission).map { ($0 * $1).sum() }
        let weights = SIMD3(bands[0], bands[1], bands[2])
        return weights / weights.sum()
    }

    private var characteristic: (start: Float, mid: Float, samples: [Float]) {
        switch self {
        case .triX: return (-3.5, -1.8, [0.34, 0.44, 0.69, 1.04, 1.41, 1.77, 2.11, 2.43, 2.74])
        case .hp5: return (0, 2.1, [0.18, 0.19, 0.26, 0.46, 0.79, 1.12, 1.44, 1.77, 2.10])
        }
    }

    private func density(logExposure: Float) -> Float {
        let curve = characteristic
        let t = max(0, (logExposure - curve.start) * 2)
        let i = Int(min(t, Float(curve.samples.count - 2)))
        return curve.samples[i] + (t - Float(i)) * (curve.samples[i + 1] - curve.samples[i])
    }

    private static let range: Float = 2.4
    private static let logTwo = Float(log10(2.0))

    private func negativeAmount(stops: Float) -> Float {
        let mid = characteristic.mid
        return min(max(0.5 + (density(logExposure: mid + stops * Self.logTwo) - density(logExposure: mid)) / Self.range, 0), 1)
    }

    private static let paperDensitySpan: Float = 2.10
    private static let paperBlack = pow(Float(10), -paperDensitySpan)

    private static func paperLogit(reflectance: Float) -> Float {
        log((reflectance - paperBlack) / (1 - reflectance))
    }

    private static let paperMid = paperLogit(reflectance: 0.18)
    private static let paperSlope = (paperLogit(reflectance: pow(10, -0.04))
        - paperLogit(reflectance: pow(10, -0.9 * paperDensitySpan))) / 0.90

    private static func paperLight(_ amount: Float) -> Float {
        // Negative density removes the same amount of log exposure from the paper.
        let densityFromMid = (amount - 0.5) * range
        return paperBlack + (1 - paperBlack) / (1 + exp(-(paperMid + densityFromMid * paperSlope)))
    }

    private static func scalarTable(encoding: LogEncoding = LogEncoding(), sample: (Float) -> Float) -> LUT3D {
        let size = 33
        let row = (0..<size).flatMap { Array(repeating: sample(Float($0) / Float(size - 1)), count: 3) }
        return try! LUT3D(size: size, encoding: encoding, values: (0..<(size * size)).flatMap { _ in row })
    }

    private func pushDensity(_ h: Float, push: Int) -> Float {
        if self == .hp5 {
            let fog = characteristic.samples[0]
            return fog + (density(logExposure:h)-fog) * (push == 1 ? 1.17 : 1.34)
        }
        // F-4017, p.7, 400TX/135, T-MAX small tank at 20°C. Absolute log H,
        // every 0.25 from -3.5. The plotted lines are labeled by development time.
        let values: [Float] = push == 1
            ? [0.3621,0.3757,0.4159,0.5052,0.6553,0.8425,1.0347,1.2260,1.4184,1.6163,1.8067,1.9849,2.1485,2.3054,2.4551,2.5925,2.6465]
            : [0.3892,0.4077,0.4607,0.5741,0.7590,0.9936,1.2275,1.4566,1.6825,1.9077,2.1221,2.3115,2.4808,2.6446,2.8066,2.9607,3.0215]
        let t = max(0,(h+3.5)*4), i = min(values.count-2,Int(t))
        return values[i]+(t-Float(i))*(values[i+1]-values[i])
    }

    public static let stocks = allCases.map { $0.makeStock(acetateHalation:false,legacyDefault:true) }

    /// Optional 135 acetate return. Default constructors keep the original film and paper.
    public func stock(acetateHalation: Bool = false) -> Stock {
        makeStock(acetateHalation:acetateHalation,legacyDefault:false)
    }

    private func makeStock(acetateHalation: Bool, legacyDefault: Bool) -> Stock {
        let film = self
        let encoding = LogEncoding(stopsBelowMidGray: 10, stopsAboveMidGray: 8)
        let negative = Self.scalarTable(encoding: encoding) {
            film.negativeAmount(stops: $0 * encoding.range - encoding.stopsBelowMidGray)
        }
        let sigma: Float = (film == .triX ? 0.017 : 0.015) / Self.range
        let curve = film.characteristic
        let netDensityOne = 0.5 + (curve.samples[0] + 1 - film.density(logExposure: curve.mid)) / Self.range
        let density: [Float] = [0, 0.18, netDensityOne, 0.85, 1]
        let grain = GrainTable(amounts: density.map { [$0, $0, $0] },
                               sigma48: [0.15, 0.58, 1, 0.90, 0.60].map { [$0 * sigma, 0, 0] })
        let process = [1,2].map { push in
            ProcessVariant(id: "push-\(push)", displayName: "Push +\(push)",
                           provenance: film == .triX ? "Kodak F-4017 p.7, T-MAX 20°C, \(push == 1 ? 9 : 11) min; time selected as push prior"
                               : "HP5 Plus DD-X push curve prior",
                           densityRange: Self.range, negative: Self.scalarTable(encoding: encoding) {
                let h = curve.mid + ($0*encoding.range-encoding.stopsBelowMidGray)*Self.logTwo
                return min(1,max(0,0.5+(film.pushDensity(h,push:push)-film.density(logExposure:curve.mid))/Self.range))
            })
        }
        let papers = BWPaper.allCases.map { paper in
            PrintMediumVariant(id: paper.rawValue,displayName: paper.displayName,medium:.silver,
                               print:Self.scalarTable { paper.light(amount:$0,range:Self.range,grade:.normal) },
                               exposurePerUnit:.one)
        }
        return Stock(id: film == .triX ? "kodak-tri-x-400" : "ilford-hp5-plus",
                     displayName: film == .triX ? "Tri-X 400" : "HP5 Plus",
                     modelledFilm: film == .triX ? "Kodak Tri-X 400" : "Ilford HP5 Plus",
                     status: "datasheet", boxSpeed: 400, densityRange: Self.range, negative: negative,
                     print: Self.scalarTable(sample: Self.paperLight), grain: grain,
                     halation: acetateHalation ? Stock.Halation(strength:0.004,greenShare:1,radiusMicrometres:180) : nil,
                     monochrome: film, manifestSchema:legacyDefault ? 2 : 3, emulationRevision:legacyDefault ? nil : "silver-2026-12-06",
                     processVariants:process, printVariants:papers)
    }
}

extension Stock {
    /// Samples the negative for CPU print predictions, after scene exposure and gamut compression.
    public func negativeAmounts(exposed: SIMD3<Float>, filter: MonochromeFilter,
                                illuminantID: String? = nil) -> SIMD3<Float> {
        if negativeCoordinateSpace == .layerLog {
            let transform = LayerExposureParameters(stock: self, illuminantID: illuminantID)
            return negative.storedSample(transform.address(transform.exposure(compressed: exposed, gain: 1), lut: negative))
        }
        let encoding = negative.encoding
        if let monochrome {
            let gray = (exposed * monochrome.weights(for: filter)).sum()
            return negative.sample(encoded: SIMD3(repeating: encoding.encode(gray)))
        }
        return negative.sample(encoded: SIMD3(encoding.encode(exposed.x), encoding.encode(exposed.y), encoding.encode(exposed.z)))
    }

    /// Scene-linear input before gamut compression or rating. Used by render predictors.
    public func sampleNegative(scene: SIMD3<Float>, settings: DevelopSettings) -> SIMD3<Float> {
        let stock = (try? resolved(processID: settings.processID, printMediumID: settings.printMediumID)) ?? self
        let gain = exp2(settings.exposureStops(boxSpeed: stock.boxSpeed))
        return stock.negativeAmounts(exposed: GamutCompression.compress(scene) * gain,
                                     filter: settings.monochromeFilter, illuminantID: settings.captureIlluminantID)
    }

    /// Applies the paper's density-domain contrast around its mid-gray, before paper clipping.
    public func paperAmounts(_ amounts: SIMD3<Float>, grade: PaperGrade) -> SIMD3<Float> {
        guard monochrome != nil else { return amounts }
        return SIMD3(repeating: 0.5 + (amounts.x - 0.5) * grade.contrast)
    }
}

/// Silver-gelatin paper density at 1024 common log-exposure coordinates per filter.
/// Manufacturer H&D shapes, calibrated to each sheet's ISO range and speed point.
public enum BWPaper: String, CaseIterable, Sendable {
    case fbClassic = "ilford-fb-classic"
    case rcDeluxe = "ilford-rc-deluxe"
    case fbWarmtone = "ilford-fb-warmtone"

    public var displayName: String {
        switch self {
        case .fbClassic: "Multigrade FB Classic"
        case .rcDeluxe: "Multigrade RC Deluxe"
        case .fbWarmtone: "Multigrade FB Warmtone"
        }
    }
    public var isoRange: [Int] {
        switch self {
        case .fbClassic: [170,140,110,95,80,60,50]
        case .rcDeluxe: [160,130,110,90,70,60,50]
        case .fbWarmtone: [170,160,130,110,90,70,50]
        }
    }
    public var isoSpeed: [Int] {
        switch self {
        case .fbClassic: [230,230,230,230,230,210,210]
        case .rcDeluxe: [240,240,240,240,240,220,220]
        case .fbWarmtone: [100,100,100,100,100,50,50]
        }
    }

    // Inverse relative log H at 33 equally spaced densities between the two endpoints.
    // FB Classic (Oct 2013) and Warmtone (July 2018), p.2, vector centerlines.
    // RC Papers (Oct 2020), p.3, NEW DELUXE raster centerlines, glossy Dmax 2.15.
    private var traces: [(Float,Float,[Float])] {
        switch self {
        case .fbClassic: return [
            (0.0229, 2.0700, [0.0564, 0.2320, 0.3301, 0.3929, 0.4566, 0.5056, 0.5711, 0.6326, 0.6878, 0.7519, 0.8150, 0.8633, 0.9208, 0.9763, 1.0320, 1.0889, 1.1397, 1.1919, 1.2435, 1.3038, 1.3566, 1.4185, 1.4814, 1.5524, 1.6291, 1.7063, 1.7846, 1.8464, 1.9196, 1.9662, 2.0430, 2.1357, 2.4859]),
            (0.0229, 2.0814, [0.1616, 0.2947, 0.3734, 0.4365, 0.4851, 0.5431, 0.6055, 0.6671, 0.7117, 0.7735, 0.8245, 0.8760, 0.9287, 0.9801, 1.0147, 1.0674, 1.1095, 1.1517, 1.2044, 1.2461, 1.2898, 1.3338, 1.3742, 1.4184, 1.4587, 1.4977, 1.5369, 1.5755, 1.6220, 1.6636, 1.7330, 1.8336, 2.4793]),
            (0.0229, 2.0700, [0.1964, 0.3168, 0.3800, 0.4418, 0.5061, 0.5573, 0.6014, 0.6535, 0.7046, 0.7555, 0.7937, 0.8328, 0.8775, 0.9164, 0.9534, 0.9867, 1.0212, 1.0521, 1.0834, 1.1091, 1.1391, 1.1657, 1.1869, 1.2108, 1.2362, 1.2615, 1.2892, 1.3203, 1.3509, 1.3871, 1.4301, 1.5176, 2.4859]),
            (0.0229, 2.0814, [0.2320, 0.3454, 0.4082, 0.4735, 0.5205, 0.5662, 0.6120, 0.6580, 0.6966, 0.7360, 0.7683, 0.7997, 0.8277, 0.8574, 0.8843, 0.9101, 0.9339, 0.9563, 0.9777, 0.9920, 1.0114, 1.0325, 1.0520, 1.0714, 1.0924, 1.1149, 1.1371, 1.1580, 1.1862, 1.2182, 1.2679, 1.3770, 2.4793]),
            (0.0229, 2.0929, [0.1898, 0.3515, 0.4252, 0.4769, 0.5214, 0.5588, 0.5928, 0.6266, 0.6535, 0.6789, 0.7050, 0.7290, 0.7504, 0.7700, 0.7895, 0.8089, 0.8286, 0.8442, 0.8604, 0.8778, 0.8941, 0.9099, 0.9270, 0.9439, 0.9582, 0.9764, 0.9968, 1.0192, 1.0451, 1.0771, 1.1288, 1.2568, 2.4859]),
            (0.0229, 2.0913, [0.5262, 0.6774, 0.7327, 0.7635, 0.7925, 0.8207, 0.8441, 0.8653, 0.8852, 0.9029, 0.9197, 0.9356, 0.9517, 0.9678, 0.9819, 0.9959, 1.0106, 1.0251, 1.0385, 1.0519, 1.0652, 1.0784, 1.0941, 1.1103, 1.1258, 1.1414, 1.1597, 1.1820, 1.2069, 1.2334, 1.2825, 1.3697, 2.4801]),
            (0.0229, 2.1027, [0.6381, 0.7419, 0.7891, 0.8193, 0.8432, 0.8646, 0.8843, 0.9003, 0.9164, 0.9326, 0.9479, 0.9625, 0.9761, 0.9892, 1.0025, 1.0160, 1.0285, 1.0404, 1.0537, 1.0672, 1.0807, 1.0940, 1.1074, 1.1236, 1.1389, 1.1549, 1.1729, 1.1938, 1.2206, 1.2539, 1.3002, 1.4204, 2.4735]),
        ]
        case .rcDeluxe: return [
            (0.0600, 2.1500, [1.4700, 1.5489, 1.6277, 1.7066, 1.7855, 1.8644, 1.9432, 2.0221, 2.0867, 2.1312, 2.1813, 2.2405, 2.2997, 2.3589, 2.4172, 2.4742, 2.5299, 2.5834, 2.6341, 2.6849, 2.7399, 2.7885, 2.8370, 2.8877, 2.9384, 2.9946, 3.0476, 3.1067, 3.1747, 3.2502, 3.3525, 3.4895, 3.9300]),
            (0.0600, 2.1500, [1.4700, 1.5489, 1.6277, 1.7066, 1.7855, 1.8644, 1.9432, 2.0221, 2.0867, 2.1312, 2.1761, 2.2273, 2.2785, 2.3297, 2.3770, 2.4264, 2.4679, 2.5088, 2.5504, 2.5891, 2.6275, 2.6623, 2.7052, 2.7404, 2.7754, 2.8124, 2.8527, 2.8935, 2.9398, 2.9944, 3.0630, 3.1977, 3.9300]),
            (0.0600, 2.1500, [1.4700, 1.5489, 1.6277, 1.7066, 1.7855, 1.8644, 1.9432, 2.0221, 2.0867, 2.1312, 2.1691, 2.2092, 2.2494, 2.2895, 2.3256, 2.3580, 2.3932, 2.4206, 2.4489, 2.4742, 2.5030, 2.5249, 2.5503, 2.5736, 2.5971, 2.6225, 2.6512, 2.6810, 2.7165, 2.7579, 2.8125, 2.9341, 3.9300]),
            (0.0600, 2.1500, [1.4700, 1.5489, 1.6277, 1.7066, 1.7855, 1.8644, 1.9432, 2.0221, 2.0867, 2.1312, 2.1633, 2.1944, 2.2255, 2.2566, 2.2840, 2.3101, 2.3322, 2.3537, 2.3752, 2.3953, 2.4143, 2.4341, 2.4534, 2.4729, 2.4925, 2.5116, 2.5349, 2.5569, 2.5862, 2.6261, 2.6807, 2.8256, 3.9300]),
            (0.0600, 2.1500, [1.4700, 1.5489, 1.6277, 1.7066, 1.7855, 1.8644, 1.9432, 2.0221, 2.0867, 2.1312, 2.1556, 2.1747, 2.1937, 2.2128, 2.2326, 2.2519, 2.2702, 2.2868, 2.3023, 2.3192, 2.3368, 2.3527, 2.3682, 2.3857, 2.4031, 2.4209, 2.4424, 2.4645, 2.4931, 2.5254, 2.5722, 2.6994, 3.9300]),
            (0.0600, 2.1500, [1.9700, 2.1118, 2.1592, 2.1924, 2.2199, 2.2417, 2.2638, 2.2865, 2.3042, 2.3202, 2.3360, 2.3537, 2.3713, 2.3859, 2.3992, 2.4101, 2.4239, 2.4376, 2.4514, 2.4651, 2.4775, 2.4896, 2.5029, 2.5298, 2.5802, 2.6305, 2.6809, 2.7313, 2.7816, 2.8320, 2.8823, 2.9327, 3.9300]),
            (0.0600, 2.1500, [1.9700, 2.1823, 2.2267, 2.2563, 2.2761, 2.2979, 2.3200, 2.3315, 2.3492, 2.3652, 2.3798, 2.3931, 2.4063, 2.4196, 2.4329, 2.4438, 2.4576, 2.4713, 2.4851, 2.4989, 2.5112, 2.5233, 2.5366, 2.5621, 2.6085, 2.6548, 2.7012, 2.7476, 2.7940, 2.8404, 2.8867, 2.9331, 3.9300]),
        ]
        case .fbWarmtone: return [
            (0.0132, 2.2265, [1.6982, 1.9107, 1.9760, 2.0309, 2.0831, 2.1337, 2.1819, 2.2273, 2.2737, 2.3176, 2.3622, 2.4068, 2.4509, 2.4958, 2.5406, 2.5878, 2.6308, 2.6744, 2.7178, 2.7644, 2.8145, 2.8746, 2.9525, 3.0575, 3.1821, 3.3035, 3.3967, 3.4681, 3.5220, 3.5641, 3.6029, 3.6530, 3.9546]),
            (0.0206, 2.2279, [1.7333, 1.9350, 1.9996, 2.0542, 2.1029, 2.1457, 2.1860, 2.2279, 2.2710, 2.3149, 2.3590, 2.4050, 2.4521, 2.4967, 2.5438, 2.5887, 2.6345, 2.6797, 2.7224, 2.7662, 2.8177, 2.8746, 2.9354, 2.9990, 3.0625, 3.1227, 3.1752, 3.2200, 3.2617, 3.3049, 3.3547, 3.4156, 3.8432]),
            (0.0029, 2.2221, [1.6689, 1.8701, 1.9755, 2.0397, 2.0934, 2.1363, 2.1766, 2.2192, 2.2596, 2.3023, 2.3448, 2.3867, 2.4286, 2.4703, 2.5124, 2.5539, 2.5938, 2.6353, 2.6753, 2.7171, 2.7587, 2.8008, 2.8413, 2.8759, 2.9074, 2.9375, 2.9677, 2.9976, 3.0298, 3.0672, 3.1133, 3.1778, 3.6454]),
            (0.0015, 2.2176, [1.6762, 1.9084, 1.9913, 2.0514, 2.1044, 2.1498, 2.1919, 2.2291, 2.2642, 2.2992, 2.3357, 2.3715, 2.4080, 2.4434, 2.4791, 2.5128, 2.5469, 2.5789, 2.6107, 2.6416, 2.6705, 2.6970, 2.7214, 2.7439, 2.7647, 2.7848, 2.8066, 2.8286, 2.8543, 2.8835, 2.9226, 2.9822, 3.5458]),
            (0.0015, 2.2235, [1.5663, 1.9516, 2.0285, 2.0874, 2.1328, 2.1728, 2.2098, 2.2450, 2.2757, 2.3060, 2.3349, 2.3608, 2.3852, 2.4102, 2.4329, 2.4573, 2.4785, 2.4992, 2.5196, 2.5387, 2.5564, 2.5751, 2.5930, 2.6129, 2.6300, 2.6504, 2.6711, 2.6934, 2.7232, 2.7604, 2.8046, 2.8656, 3.8652]),
            (0.0044, 2.2324, [1.7084, 2.3410, 2.4479, 2.4992, 2.5314, 2.5532, 2.5725, 2.5936, 2.6147, 2.6352, 2.6536, 2.6704, 2.6877, 2.7031, 2.7179, 2.7316, 2.7443, 2.7559, 2.7668, 2.7786, 2.7895, 2.8013, 2.8133, 2.8264, 2.8405, 2.8542, 2.8691, 2.8856, 2.9013, 2.9181, 2.9442, 2.9798, 3.5780]),
            (0.0074, 2.2324, [2.1480, 2.4406, 2.5046, 2.5325, 2.5510, 2.5664, 2.5788, 2.5914, 2.6065, 2.6203, 2.6355, 2.6494, 2.6622, 2.6751, 2.6856, 2.6960, 2.7069, 2.7196, 2.7312, 2.7428, 2.7532, 2.7634, 2.7694, 2.7799, 2.7937, 2.8085, 2.8250, 2.8415, 2.8595, 2.8752, 2.8970, 2.9325, 3.8623]),
        ]
        }
    }

    private static let tables = Dictionary(uniqueKeysWithValues: allCases.map { ($0,$0.makeTable()) })
    public var densities: [Float] { Self.tables[self]! }

    private func makeTable() -> [Float] {
        let ranges = isoRange, speeds = isoSpeed
        return traces.enumerated().flatMap { grade, trace -> [Float] in
            let (lo, hi, x) = trace
            func h(_ d: Float) -> Float {
                let t = min(32,max(0,(d-lo)*32/(hi-lo))), i = min(31,Int(t))
                return x[i]+(t-Float(i))*(x[i+1]-x[i])
            }
            let slope = (h(lo+0.9*(hi-lo))-h(lo+0.04))/(Float(ranges[grade])/100)
            let pivot = h(lo+0.6), speed = log10(1000/Float(speeds[grade]))
            return (0..<1024).map { i in
                let at = pivot+(-1.5+4*Float(i)/1023-speed)*slope
                let upper = x.firstIndex { $0 >= at } ?? 32, lower = max(0,upper-1)
                let f = min(1,max(0,(at-x[lower])/max(1e-8,x[upper]-x[lower])))
                return lo+(Float(lower)+f)*(hi-lo)/32
            }
        }
    }

    private static let aims = Dictionary(uniqueKeysWithValues: allCases.map { ($0,$0.grayExposure()) })
    var aim: Float { Self.aims[self]! }
    private func grayExposure() -> Float {
        let normal = densities[3072..<4096], i = normal.firstIndex { $0 >= -log10(0.18) }!
        let f = (-log10(Float(0.18))-normal[i-1])/(normal[i]-normal[i-1])
        return -1.5+4*(Float(i-3073)+f)/1023
    }
    func light(amount: Float, range: Float, grade: PaperGrade) -> Float {
        let h = aim - (amount-0.5)*range
        let t = min(1023,max(0,(h+1.5)*(1023/4))), i = min(1022,Int(t)), start = (grade.rawValue+1)*1024
        let d = densities
        return pow(10,-(d[start+i]+(t-Float(i))*(d[start+i+1]-d[start+i])))
    }
    func texture(_ device: MTLDevice) throws -> MTLTexture {
        let d = MTLTextureDescriptor()
        d.textureType = .type3D; d.pixelFormat = .r32Float; d.width = 1024; d.height = 7; d.depth = 1
        d.usage = .shaderRead; d.storageMode = .shared
        guard let t = device.makeTexture(descriptor:d) else { throw GPUError.textureAllocation }
        t.replace(region:MTLRegionMake3D(0,0,0,1024,7,1),mipmapLevel:0,slice:0,withBytes:densities,bytesPerRow:4096,bytesPerImage:28672)
        return t
    }
}

extension Stock {
    var silverPaper: BWPaper? { resolvedPrintMediumID.flatMap(BWPaper.init(rawValue:)) }
}
